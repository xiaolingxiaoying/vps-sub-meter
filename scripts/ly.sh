#!/usr/bin/env bash
set -uo pipefail

root=/
if [[ $# -eq 2 && $1 == --root && -n $2 ]]; then
  root=$2
elif [[ $# -ne 0 ]]; then
  printf '用法: ly [--root 目录]\n' >&2
  exit 2
fi
prefix=${root%/}
config_path=$prefix/etc/vps-sub-meter/config.toml
script_dir=$prefix/usr/local/lib/vps-sub-meter
core_helper=$script_dir/core-paths.sh
if [[ ! -r $core_helper ]]; then core_helper="$(dirname -- "${BASH_SOURCE[0]}")/core-paths.sh"; fi
. "$core_helper" || exit 2

vsm() { "$prefix/usr/local/bin/vps-sub-meter" --root "$root" "$@"; }

shopt -s checkwinsize 2>/dev/null || true

interactive=false
color=false
if [[ -t 0 && -t 1 && -t 2 ]]; then
  interactive=true
  if [[ ${TERM:-dumb} != dumb && -z ${NO_COLOR:-} ]]; then color=true; fi
fi

alt_screen_active=false
winch_resized=0
version_bg_pid=''
version_check_incomplete=0
RAW_TERM_COLS=80
RAW_TERM_LINES=24
TERM_COLS=80
TERM_LINES=24
LAST_RAW_COLS=0
LAST_RAW_LINES=0
VIS_W=0

# ── 缓存的面板展示数据（窗口缩放重绘时复用，避免闪烁与重复查询） ──
VPS_INFO_LOADED=0
VPS_OS='未知'
VPS_KERNEL='未知'
VPS_CPU='未知'
VPS_VIRT='未知'
VPS_BBR='未知'
VPS_IPV4='无'
VPS_IPV6='无'
VPS_PUB_IPV4_CACHE=''

CUR_VSM_VER=''
CUR_XRAY_VER='未安装'
CUR_SB_VER='未安装'
CUR_CF_VER='未安装'
XRAY_VERSION_LABEL='未安装'
SB_VERSION_LABEL='未安装'
CF_VERSION_LABEL='未安装'
SVC_VSM_RAW=''
SVC_XRAY_RAW=''
SVC_SB_RAW=''
SVC_ARGO_RAW=''
SVC_VSM_STATE='未知'
SVC_XRAY_STATE='未知'
SVC_SB_STATE='未知'
SVC_ARGO_STATE='未启用'

LATEST_VSM_VER=''
LATEST_XRAY_VER=''
LATEST_SB_VER=''
LATEST_CF_VER=''
HAS_VSM_UPDATE=0
HAS_XRAY_UPDATE=0
HAS_SB_UPDATE=0
HAS_CF_UPDATE=0

DASH_INITIALIZED=0
DASH_STATUS_JSON=''
DASH_CONFIG_JSON=''
DASH_CERT_SUMMARY='未初始化'
DASH_CERT_SHORT='未初始化'
DASH_CERT_WARN=0
DASH_CERT_AUTO_STATE='未知'
DASH_CERT_RENEW_FAILED=0
DASH_CERT_RENEW_ERR=''
DASH_CERT_RENEW_TIME=''
DASH_CERT_RENEW_COUNT=0
DASH_REALITY_SNI='—'
DASH_NODES_LINE1=''
DASH_NODES_LINE2=''
DASH_NODES_COMPACT=''
DASH_PROFILE_NAME=''
DASH_ARGO_PROFILE_NAME=''
DASH_ARGO_IPS_FILE='/etc/vps-sub-meter/argo-ips.txt'

# 解构后的状态缓存
ST_HOST_ADDR=''
ST_HTTPS_ON='false'
ST_UP_B=0
ST_DOWN_B=0
ST_TOT_B=0
ST_LIM_B=0
ST_TZ='UTC'
ST_RESET_TS=0
ST_IFACE='eth0'
ST_GEN_ID=''
ST_NODE_CNT=0
ST_ARGO_ON='false'
ST_PENDING='false'
ST_CERT_RENEW_STATUS=''
ST_CERT_RENEW_TS=0
ST_CERT_RENEW_CNT=1
ST_CERT_RENEW_ERR=''

# 解构后的配置缓存
CFG_DOMAIN=''
CFG_CERT_MODE='auto'
CFG_HTTP_PORT='2080'
CFG_ARGO_ENABLED='false'
CFG_REALITY_SNI=''
CFG_REALITY_ON='true'

paint() {
  if "$color"; then
    printf '\033[%sm%s\033[0m' "$1" "$2"
  else
    printf '%s' "$2"
  fi
}

enter_alt_screen() {
  if "$interactive" && [[ ${TERM:-dumb} != dumb ]] && ! "$alt_screen_active"; then
    printf '\033[?1049h\033[?25h'
    alt_screen_active=true
  fi
}

leave_alt_screen() {
  if "$alt_screen_active"; then
    printf '\033[0m\033[?25h\033[?1049l'
    alt_screen_active=false
  fi
}

cleanup() {
  if [[ -n ${version_bg_pid:-} ]]; then
    kill "$version_bg_pid" 2>/dev/null || true
    wait "$version_bg_pid" 2>/dev/null || true
    version_bg_pid=''
  fi
  leave_alt_screen
}

clear_screen() {
  if "$interactive" && [[ ${TERM:-dumb} != dumb ]]; then
    printf '\033[H\033[2J\033[3J'
  fi
}

query_raw_term_size() {
  local size rows='' cols=''
  if "$interactive"; then
    if size=$(stty size </dev/tty 2>/dev/null) && [[ $size =~ ^([0-9]+)[[:space:]]+([0-9]+)$ ]]; then
      rows=${BASH_REMATCH[1]}
      cols=${BASH_REMATCH[2]}
    fi
    if [[ -z $cols ]] && command -v tput >/dev/null 2>&1; then
      rows=$(tput lines 2>/dev/null || true)
      cols=$(tput cols 2>/dev/null || true)
    fi
  fi
  if [[ $rows =~ ^[0-9]+$ && $cols =~ ^[0-9]+$ ]] && ((rows > 0 && cols > 0)); then
    RAW_TERM_LINES=$rows
    RAW_TERM_COLS=$cols
    return 0
  fi
  return 1
}

refresh_term_size() {
  local rows='' cols=''
  if query_raw_term_size; then
    rows=$RAW_TERM_LINES
    cols=$RAW_TERM_COLS
  else
    rows=${LINES:-24}
    cols=${COLUMNS:-80}
    [[ $rows =~ ^[0-9]+$ ]] && ((rows > 0)) || rows=24
    [[ $cols =~ ^[0-9]+$ ]] && ((cols > 0)) || cols=80
    RAW_TERM_LINES=$rows
    RAW_TERM_COLS=$cols
  fi
  ((rows < 16)) && rows=16
  ((cols < 48)) && cols=48
  TERM_LINES=$rows
  TERM_COLS=$cols
}

panel_width() {
  local w=$((TERM_COLS - 2))
  ((w > 116)) && w=116
  ((w < 46)) && w=46
  printf '%d' "$w"
}

calc_vis_width() {
  local LC_ALL=C
  local s=$1 clean='' i=0 n byte width=0
  while [[ $s =~ ^([^$'\033']*)$'\033'\[[0-9\;]*[a-zA-Z](.*)$ ]]; do
    clean+=${BASH_REMATCH[1]}
    s=${BASH_REMATCH[2]}
  done
  clean+=$s
  n=${#clean}
  while ((i < n)); do
    printf -v byte '%d' "'${clean:i:1}"
    if ((byte < 128)); then
      ((width += 1, i += 1))
    elif ((byte < 224)); then
      ((width += 1, i += 2))
    elif ((byte < 240)); then
      if ((byte == 226 && i + 2 < n)); then
        ((width += 1))
      else
        ((width += 2))
      fi
      ((i += 3))
    else
      ((width += 2, i += 4))
    fi
  done
  VIS_W=$width
}

vis_width() {
  calc_vis_width "$1"
  printf '%d' "$VIS_W"
}

repeat_char() {
  local ch=$1 count=$2 out=''
  ((count <= 0)) && return 0
  printf -v out '%*s' "$count" ''
  printf '%s' "${out// /$ch}"
}

pad_right() {
  local text=$1 target=$2 pad
  calc_vis_width "$text"
  printf '%s' "$text"
  if ((VIS_W < target)); then
    pad=$((target - VIS_W))
    printf '%*s' "$pad" ''
  fi
}

hr_line() {
  local ch=${1:-─} style=${2:-2} w
  w=$((TERM_COLS - 2))
  ((w > 116)) && w=116
  ((w < 46)) && w=46
  printf ' '
  paint "$style" "$(repeat_char "$ch" "$w")"
  printf '\n'
}

section_bar() {
  local title=$1 w fill
  w=$((TERM_COLS - 2))
  ((w > 116)) && w=116
  ((w < 46)) && w=46
  calc_vis_width "$title"
  fill=$((w - VIS_W - 4))
  ((fill < 2)) && fill=2
  printf ' '
  paint 2 '── '
  paint '1;36' "$title"
  paint 2 " $(repeat_char '─' "$fill")"
  printf '\n'
}

print_kv_pair() {
  local l_key=$1 l_val=$2 r_key=${3-} r_val=${4-}
  local w col_w left_text right_text lw rw
  w=$((TERM_COLS - 2))
  ((w > 116)) && w=116
  ((w < 46)) && w=46
  left_text="$(paint 2 "${l_key}:") ${l_val}"
  if [[ -z $r_key ]]; then
    printf '  %s\n' "$left_text"
    return 0
  fi
  right_text="$(paint 2 "${r_key}:") ${r_val}"
  if ((TERM_COLS >= 88)); then
    col_w=$((w / 2))
    calc_vis_width "$left_text"
    lw=$VIS_W
    calc_vis_width "$right_text"
    rw=$VIS_W
    if ((lw + 2 <= col_w && col_w + rw <= w)); then
      printf '  %s%s\n' "$(pad_right "$left_text" "$col_w")" "$right_text"
      return 0
    fi
  fi
  printf '  %s\n' "$left_text"
  printf '  %s\n' "$right_text"
}

menu_heading() {
  local title=$1
  if "$interactive"; then
    clear_screen
    refresh_term_size
    hr_line '━' '36'
    printf '  '
    paint '1;36' "$title"
    printf '\n'
    hr_line '─' '2'
  else
    printf '\n'
    paint 2 '------------------------------------------------'
    printf '\n'
    paint '1;36' "$title"
    printf '\n'
  fi
}

menu_section() {
  if "$interactive"; then
    ((TERM_LINES >= 30)) && printf '\n'
    section_bar "$1"
  else
    printf '\n'
    paint '1;36' "$1"
    printf '\n'
  fi
}

menu_item() {
  local number
  printf -v number '%2s.' "$1"
  printf '  '
  paint "${3:-32}" "$number"
  printf ' %s\n' "$2"
}

ask() {
  local label=$1 default=${2-}
  paint '1;33' "$label" >&2
  if [[ -n $default ]]; then printf ' [%s]' "$default" >&2; fi
  printf ': ' >&2
  IFS= read -r answer || return 1
  answer=${answer#"${answer%%[![:space:]]*}"}
  answer=${answer%"${answer##*[![:space:]]}"}
  [[ $answer != 0 ]] || return 1
  answer=${answer:-$default}
}

choose() {
  local last=$1
  shift
  while ask "$@" && [[ $answer != 0 ]]; do
    if [[ $answer =~ ^[1-9][0-9]?$ ]] && ((answer <= last)); then
      return 0
    fi
    printf '请输入 0–%s 之间的编号。\n' "$last" >&2
  done
  return 1
}

confirm() {
  choose 2 "$1（1 是 / 2 否 / 0 返回）" "$2" && [[ $answer == 1 ]]
}

ask_port() {
  local label=$1 default=${2-} mode=${3:-any} value
  while ask "$label" "$default"; do
    if [[ $answer =~ ^[0-9]{1,5}$ ]]; then
      value=$((10#$answer))
      if [[ $mode == node ]]; then
        if ((value == 443 || (value >= 1024 && value <= 65535))); then
          answer=$value
          return 0
        fi
      elif ((value >= 1 && value <= 65535)); then
        answer=$value
        return 0
      fi
    fi
    if [[ $mode == node ]]; then
      printf '请输入 443 或 1024–65535 之间的端口。\n' >&2
    else
      printf '请输入 1–65535 之间的端口。\n' >&2
    fi
  done
  return 1
}

ask_tunnel_token() {
  local prompt=${1:-'Cloudflare Tunnel Token（0 返回）'}
  paint '1;33' "$prompt" >&2
  printf ': ' >&2
  IFS= read -rs answer || return 1
  printf '\n' >&2
  [[ $answer != 0 ]]
}

is_ip_host() {
  local value=${1-}
  [[ -z $value || $value == *:* || $value =~ ^([0-9]+\.){3}[0-9]+$ ]]
}

pause_if_interactive() {
  local label=${1:-'按回车返回上一级菜单'}
  if "$interactive"; then
    printf '\n' >&2
    ask "$label" '' || true
  fi
}

require_initialized() {
  if [[ ! -e $config_path ]]; then
    printf '尚未初始化配置，请先选择「i. 初始化向导」或「7 → 2」完成初始化。\n' >&2
    pause_if_interactive '按回车返回主菜单'
    return 1
  fi
}

run_less_or_print() {
  local content=$1
  if "$interactive" && command -v less >/dev/null 2>&1; then
    printf '%s\n' "$content" | less -R || true
  else
    printf '%s\n' "$content"
    pause_if_interactive
  fi
}

# ── 版本比较与远程更新检查 ──

normalize_ver() {
  local v=${1-}
  v=${v#v}
  v=${v#sbctl-v}
  v=${v%%[[:space:]]*}
  printf '%s' "$v"
}

version_gt() {
  local cand cur top
  cand=$(normalize_ver "$1")
  cur=$(normalize_ver "$2")
  [[ $cand =~ ^[0-9]+(\.[0-9]+)*([-.][0-9A-Za-z.]+)?$ ]] || return 1
  [[ $cur =~ ^[0-9]+(\.[0-9]+)*([-.][0-9A-Za-z.]+)?$ ]] || return 1
  [[ $cand != "$cur" ]] || return 1
  top=$(printf '%s\n%s\n' "$cand" "$cur" | sort -V 2>/dev/null | tail -n1)
  [[ $top == "$cand" ]]
}

version_cache_path() {
  local dir=$prefix/var/lib/vps-sub-meter
  if [[ $root == / && -d $dir && -w $dir ]]; then
    printf '%s/.ly-version-cache' "$dir"
  else
    printf '%s/.vsm-ly-version-cache' "${XDG_CACHE_HOME:-${HOME:-/tmp}}"
  fi
}

read_version_cache() {
  local file k v
  file=$(version_cache_path)
  [[ -r $file ]] || return 1
  local vsm_v='' xray_v='' sb_v='' cf_v='' ip4=''
  while IFS='=' read -r k v; do
    case $k in
      vsm) [[ $v =~ ^[0-9A-Za-z._-]*$ ]] && vsm_v=$v ;;
      xray) [[ $v =~ ^[0-9A-Za-z._-]*$ ]] && xray_v=$v ;;
      singbox) [[ $v =~ ^[0-9A-Za-z._-]*$ ]] && sb_v=$v ;;
      cloudflared) [[ $v =~ ^[0-9A-Za-z._-]*$ ]] && cf_v=$v ;;
      ipv4) [[ $v =~ ^[0-9.]*$ ]] && ip4=$v ;;
    esac
  done <"$file"
  LATEST_VSM_VER=$vsm_v
  LATEST_XRAY_VER=$xray_v
  LATEST_SB_VER=$sb_v
  LATEST_CF_VER=$cf_v
  if [[ -n $ip4 ]]; then VPS_PUB_IPV4_CACHE=$ip4; fi
}

fetch_github_latest_tag() {
  local repo=$1 eff tag=''
  eff=$(curl --disable -fsSLI --noproxy '*' --connect-timeout 2 --max-time 3 \
    -o /dev/null -w '%{url_effective}' "https://github.com/${repo}/releases/latest" 2>/dev/null || true)
  if [[ $eff == */releases/tag/* ]]; then
    tag=${eff##*/releases/tag/}
    tag=${tag%%\?*}
    tag=${tag%%#*}
  fi
  if [[ -z $tag ]]; then
    tag=$(curl --disable -fsSL --noproxy '*' --connect-timeout 2 --max-time 3 \
      -H 'Accept: application/vnd.github+json' \
      "https://api.github.com/repos/${repo}/releases/latest" 2>/dev/null \
      | jq -r '.tag_name // empty' 2>/dev/null || true)
  fi
  tag=$(normalize_ver "$tag")
  [[ $tag =~ ^[0-9]+(\.[0-9]+)+([-.][0-9A-Za-z.]+)?$ ]] && printf '%s' "$tag"
}

refresh_version_cache_worker() {
  local file dir tmp vsm_v='' xray_v='' sb_v='' cf_v='' ip4='' now work
  file=$(version_cache_path)
  dir=$(dirname "$file")
  mkdir -p "$dir" 2>/dev/null || return 1
  work=$(mktemp -d 2>/dev/null) || return 1
  trap 'rm -rf -- "$work"' EXIT
  trap 'exit 1' INT TERM
  read_version_cache || true
  (fetch_github_latest_tag 'xiaolingxiaoying/vps-sub-meter' >"$work/vsm" 2>/dev/null || true) &
  (fetch_github_latest_tag 'XTLS/Xray-core' >"$work/xray" 2>/dev/null || true) &
  (fetch_github_latest_tag 'SagerNet/sing-box' >"$work/sb" 2>/dev/null || true) &
  (fetch_github_latest_tag 'cloudflare/cloudflared' >"$work/cf" 2>/dev/null || true) &
  if [[ -z $VPS_PUB_IPV4_CACHE ]]; then
    (
      local ip=''
      ip=$(curl --disable -4 --noproxy '*' --fail --silent --connect-timeout 2 --max-time 3 \
        https://api.ipify.org 2>/dev/null || true)
      [[ $ip =~ ^([0-9]+\.){3}[0-9]+$ ]] && printf '%s' "$ip" >"$work/ip4"
    ) &
  fi
  wait
  vsm_v=$(cat "$work/vsm" 2>/dev/null || true)
  xray_v=$(cat "$work/xray" 2>/dev/null || true)
  sb_v=$(cat "$work/sb" 2>/dev/null || true)
  cf_v=$(cat "$work/cf" 2>/dev/null || true)
  ip4=$(cat "$work/ip4" 2>/dev/null || true)
  if [[ -z $vsm_v$xray_v$sb_v$cf_v$ip4 ]]; then return 1; fi
  read_version_cache || true
  now=$(date +%s 2>/dev/null || printf '0')
  (
    umask 077
    tmp=$(mktemp "${dir}/.vsm-ver.XXXXXX") || exit 1
    trap 'rm -f -- "$tmp"' EXIT
    printf 'ts=%s\nvsm=%s\nxray=%s\nsingbox=%s\ncloudflared=%s\nipv4=%s\n' \
      "$now" "${vsm_v:-$LATEST_VSM_VER}" "${xray_v:-$LATEST_XRAY_VER}" \
      "${sb_v:-$LATEST_SB_VER}" "${cf_v:-$LATEST_CF_VER}" "${ip4:-$VPS_PUB_IPV4_CACHE}" >"$tmp" &&
      mv -fT -- "$tmp" "$file"
  ) 2>/dev/null || return 1
  [[ -n $vsm_v && -n $xray_v && -n $sb_v && -n $cf_v ]]
}

start_version_check_async() {
  [[ $root == / ]] || return 0
  "$interactive" || return 0
  if [[ -n $version_bg_pid ]] && ! finish_version_check; then
    return 0
  fi
  refresh_version_cache_worker </dev/null >/dev/null 2>&1 &
  version_bg_pid=$!
}

finish_version_check() {
  [[ -n $version_bg_pid ]] && ! kill -0 "$version_bg_pid" 2>/dev/null || return 1
  version_check_incomplete=0
  wait "$version_bg_pid" 2>/dev/null || version_check_incomplete=1
  version_bg_pid=''
  read_version_cache || true
  evaluate_update_flags
  if [[ $VPS_IPV4 == 无 && -n $VPS_PUB_IPV4_CACHE ]]; then
    VPS_IPV4=$VPS_PUB_IPV4_CACHE
  fi
}

evaluate_update_flags() {
  HAS_VSM_UPDATE=0
  HAS_XRAY_UPDATE=0
  HAS_SB_UPDATE=0
  HAS_CF_UPDATE=0
  if [[ -n $LATEST_VSM_VER && -n $CUR_VSM_VER ]] && version_gt "$LATEST_VSM_VER" "$CUR_VSM_VER"; then
    HAS_VSM_UPDATE=1
  fi
  if [[ -n $LATEST_XRAY_VER && $CUR_XRAY_VER != '未安装' ]] && version_gt "$LATEST_XRAY_VER" "$CUR_XRAY_VER"; then
    HAS_XRAY_UPDATE=1
  fi
  if [[ -n $LATEST_SB_VER && $CUR_SB_VER != '未安装' ]] && version_gt "$LATEST_SB_VER" "$CUR_SB_VER"; then
    HAS_SB_UPDATE=1
  fi
  if [[ -n $LATEST_CF_VER && $CUR_CF_VER != '未安装' ]] && version_gt "$LATEST_CF_VER" "$CUR_CF_VER"; then
    HAS_CF_UPDATE=1
  fi
}

# ── VPS 状态、内核状态、节点/证书采集 ──

is_private_ipv4() {
  local ip=$1
  [[ $ip =~ ^(10\.|127\.|169\.254\.|192\.168\.|172\.(1[6-9]|2[0-9]|3[01])\.|100\.(6[4-9]|[7-9][0-9]|1[01][0-9]|12[0-7])\.) ]]
}

collect_vps_info() {
  if [[ $root != / ]]; then
    VPS_OS='沙箱环境'
    VPS_KERNEL='—'
    VPS_CPU='—'
    VPS_VIRT='沙箱'
    VPS_BBR='—'
    VPS_IPV4='无'
    VPS_IPV6='无'
    VPS_INFO_LOADED=1
    return 0
  fi

  if ((VPS_INFO_LOADED == 0)); then
    if [[ -r /etc/os-release ]]; then
      VPS_OS=$(. /etc/os-release 2>/dev/null && printf '%s' "${PRETTY_NAME:-${NAME:-Linux}}")
    else
      VPS_OS=$(uname -s 2>/dev/null || printf 'Linux')
    fi
    VPS_KERNEL=$(uname -r 2>/dev/null || printf '未知')

    local cores cpu_model
    cores=$(nproc 2>/dev/null || grep -c '^processor' /proc/cpuinfo 2>/dev/null || printf '1')
    cpu_model=$(awk -F: '
      /^[[:space:]]*(model name|Hardware|Processor|cpu model)[[:space:]]*:/ {
        v=$2
        gsub(/^[[:space:]]+|[[:space:]]+$/, "", v)
        gsub(/[[:space:]]+/, " ", v)
        if (v != "") { print v; exit }
      }' /proc/cpuinfo 2>/dev/null || true)
    if [[ -n $cpu_model ]]; then
      ((${#cpu_model} > 28)) && cpu_model="${cpu_model:0:25}..."
      VPS_CPU="${cores}核 · ${cpu_model}"
    else
      VPS_CPU="${cores}核"
    fi

    local virt=''
    if command -v systemd-detect-virt >/dev/null 2>&1; then
      virt=$(systemd-detect-virt 2>/dev/null || true)
    fi
    case ${virt,,} in
      none) VPS_VIRT='物理机 / 无' ;;
      kvm) VPS_VIRT='KVM' ;;
      qemu) VPS_VIRT='QEMU' ;;
      vmware) VPS_VIRT='VMware' ;;
      microsoft|hyperv) VPS_VIRT='Hyper-V' ;;
      xen) VPS_VIRT='Xen' ;;
      lxc) VPS_VIRT='LXC' ;;
      openvz) VPS_VIRT='OpenVZ' ;;
      docker) VPS_VIRT='Docker' ;;
      wsl) VPS_VIRT='WSL' ;;
      '') VPS_VIRT='未知' ;;
      *) VPS_VIRT=$virt ;;
    esac
    VPS_INFO_LOADED=1
  fi

  local cc qdisc
  cc=$(tr -d '[:space:]' </proc/sys/net/ipv4/tcp_congestion_control 2>/dev/null || true)
  qdisc=$(tr -d '[:space:]' </proc/sys/net/core/default_qdisc 2>/dev/null || true)
  if [[ -n $cc ]]; then
    VPS_BBR=${qdisc:+"$cc ($qdisc)"}
    VPS_BBR=${VPS_BBR:-$cc}
  else
    VPS_BBR='未知'
  fi

  local ip4='' addr cfg_ip=''
  if command -v ip >/dev/null 2>&1; then
    while read -r addr; do
      addr=${addr%%/*}
      [[ -n $addr ]] || continue
      if ! is_private_ipv4 "$addr"; then
        ip4=$addr
        break
      fi
    done < <(ip -4 -o addr show scope global 2>/dev/null | awk '{print $4}')
  fi
  if [[ -z $ip4 && -n $DASH_CONFIG_JSON ]]; then
    cfg_ip=$(jq -r '.public_ip // empty' <<<"$DASH_CONFIG_JSON" 2>/dev/null || true)
    [[ $cfg_ip =~ ^([0-9]+\.){3}[0-9]+$ ]] && ! is_private_ipv4 "$cfg_ip" && ip4=$cfg_ip
  fi
  if [[ -z $ip4 && -n $VPS_PUB_IPV4_CACHE ]]; then
    ip4=$VPS_PUB_IPV4_CACHE
  fi
  VPS_IPV4=${ip4:-无}

  local ip6=''
  if command -v ip >/dev/null 2>&1; then
    while read -r addr; do
      addr=${addr%%/*}
      [[ -n $addr ]] || continue
      case ${addr,,} in
        fe80:*|fc*|fd*) continue ;;
        *) ip6=$addr; break ;;
      esac
    done < <(ip -6 -o addr show scope global 2>/dev/null | awk '{print $4}')
  fi
  VPS_IPV6=${ip6:-无}
}

format_svc_state_label() {
  local raw=${1-}
  case $raw in
    active) paint 32 '运行中' ;;
    activating|reloading) paint 33 '启动中' ;;
    failed) paint 31 '异常' ;;
    inactive|dead|'') paint 2 '未运行' ;;
    '—') printf '—' ;;
    *) printf '%s' "$raw" ;;
  esac
}

refresh_systemd_states() {
  if [[ $root != / ]] || ! command -v systemctl >/dev/null 2>&1; then
    SVC_VSM_RAW='—'
    SVC_XRAY_RAW='—'
    SVC_SB_RAW='—'
    SVC_ARGO_RAW='—'
    DASH_CERT_AUTO_STATE='未知'
  else
    local -a states=()
    mapfile -t states < <(systemctl is-active \
      vps-sub-meter.service \
      vps-sub-meter-xray.service \
      vps-sub-meter-singbox.service \
      vps-sub-meter-argo.service \
      vps-sub-meter-cert-renew.timer 2>/dev/null || true)
    SVC_VSM_RAW=${states[0]:-inactive}
    SVC_XRAY_RAW=${states[1]:-inactive}
    SVC_SB_RAW=${states[2]:-inactive}
    SVC_ARGO_RAW=${states[3]:-inactive}
    DASH_CERT_AUTO_STATE=${states[4]:-inactive}
  fi
  SVC_VSM_STATE=$(format_svc_state_label "$SVC_VSM_RAW")
  SVC_XRAY_STATE=$(format_svc_state_label "$SVC_XRAY_RAW")
  SVC_SB_STATE=$(format_svc_state_label "$SVC_SB_RAW")
  SVC_ARGO_STATE=$(format_svc_state_label "$SVC_ARGO_RAW")
}

resolve_cf_bin() {
  local host_state=$prefix/var/lib/vps-sub-meter/host-state.json rec_bin='' cand=''
  if [[ -r $host_state ]]; then
    rec_bin=$(jq -r '.cores.cloudflared.bin // empty' "$host_state" 2>/dev/null || true)
    if [[ -n $rec_bin ]]; then
      cand=$( [[ $root == / ]] && printf '%s' "$rec_bin" || printf '%s/%s' "$prefix" "${rec_bin#/}" )
      if [[ -x $cand ]]; then
        printf '%s' "$cand"
        return 0
      fi
    fi
  fi
  for cand in "$prefix/usr/local/lib/vps-sub-meter/bin/cloudflared" "$prefix/usr/local/bin/cloudflared"; do
    if [[ -x $cand ]]; then
      printf '%s' "$cand"
      return 0
    fi
  done
  if [[ $root == / ]]; then
    cand=$(command -v cloudflared 2>/dev/null || true)
    if [[ -n $cand && -x $cand ]]; then
      printf '%s' "$cand"
      return 0
    fi
  fi
  return 1
}

collect_core_and_versions() {
  local vsm_ver=''
  if [[ -n $DASH_STATUS_JSON ]]; then
    vsm_ver=$(jq -r '.version // empty' <<<"$DASH_STATUS_JSON" 2>/dev/null || true)
  fi
  if [[ -z $vsm_ver && -x $prefix/usr/local/bin/vps-sub-meter ]]; then
    vsm_ver=$(vsm --version 2>/dev/null | awk '{print $NF; exit}' || true)
  fi
  CUR_VSM_VER=$(normalize_ver "$vsm_ver")

  local xray_bin sb_bin cf_bin token_isolated=false
  if [[ -x $prefix/usr/local/bin/vps-sub-meter ]]; then
    token_isolated=$(vsm token status 2>/dev/null | jq -r '.isolated // false' 2>/dev/null || printf 'false')
  fi
  if [[ $token_isolated == true && -x $prefix/usr/local/lib/vps-sub-meter/revocable/xray ]]; then
    xray_bin="$prefix/usr/local/lib/vps-sub-meter/revocable/xray"
  else
    xray_bin=$(vsm_installed_core "$root" xray || true)
  fi
  if [[ $token_isolated == true && -x $prefix/usr/local/lib/vps-sub-meter/revocable/sing-box ]]; then
    sb_bin="$prefix/usr/local/lib/vps-sub-meter/revocable/sing-box"
  else
    sb_bin=$(vsm_installed_core "$root" sing-box || true)
  fi
  cf_bin=$(resolve_cf_bin || true)
  if [[ $root == / ]]; then
    XRAY_VERSION_LABEL=$(vsm_version_label xray vps-sub-meter-xray.service "$xray_bin")
    SB_VERSION_LABEL=$(vsm_version_label sing-box vps-sub-meter-singbox.service "$sb_bin")
    CF_VERSION_LABEL=$(vsm_version_label cloudflared vps-sub-meter-argo.service "$cf_bin")
  else
    XRAY_VERSION_LABEL=$([[ -n $xray_bin ]] && printf '已部署' || printf '未安装')
    SB_VERSION_LABEL=$([[ -n $sb_bin ]] && printf '已部署' || printf '未安装')
    CF_VERSION_LABEL=$([[ -n $cf_bin ]] && printf '已部署' || printf '未安装')
  fi
  CUR_XRAY_VER=$(normalize_ver "${XRAY_VERSION_LABEL%% →*}")
  CUR_SB_VER=$(normalize_ver "${SB_VERSION_LABEL%% →*}")
  CUR_CF_VER=$(normalize_ver "${CF_VERSION_LABEL%% →*}")

  refresh_systemd_states

  if [[ $root == / ]] && "$interactive"; then
    read_version_cache || true
  fi
  evaluate_update_flags
}

detect_cert_summary() {
  local domain=$CFG_DOMAIN mode=$CFG_CERT_MODE sni cert subject issuer end_line end_str end_ts now_ts days
  local kind='' days_txt='' short_days='' auto_suffix=''
  local le_pem acme_pem=''
  DASH_CERT_WARN=0
  DASH_CERT_RENEW_FAILED=0
  DASH_CERT_RENEW_ERR=''
  DASH_CERT_RENEW_TIME=''
  DASH_CERT_RENEW_COUNT=0

  if is_ip_host "$domain"; then
    sni='www.bing.com'
  else
    sni=$domain
  fi
  cert="$prefix/var/lib/vps-sub-meter/certificates/$sni/fullchain.pem"
  if [[ $mode == external ]]; then
    cert="$prefix/var/lib/vps-sub-meter/certificates/.external/$sni/fullchain.pem"
  fi
  if [[ ! -s $cert ]]; then
    DASH_CERT_SUMMARY="$(paint 33 "未签发 ($sni)")"
    DASH_CERT_SHORT="$(paint 33 '证书未签发')"
    DASH_CERT_WARN=1
    return 0
  fi

  local -a x509_lines=()
  mapfile -t x509_lines < <(openssl x509 -in "$cert" -noout -subject -issuer -enddate 2>/dev/null || true)
  subject=${x509_lines[0]#subject=}
  subject=${subject#"${subject%%[![:space:]]*}"}
  issuer=${x509_lines[1]#issuer=}
  issuer=${issuer#"${issuer%%[![:space:]]*}"}
  end_line=${x509_lines[2]:-}
  end_str=${end_line#notAfter=}

  le_pem="${prefix}/etc/letsencrypt/live/${sni}/fullchain.pem"
  if [[ -s "${prefix}/root/.acme.sh/${sni}_ecc/fullchain.cer" ]]; then
    acme_pem="${prefix}/root/.acme.sh/${sni}_ecc/fullchain.cer"
  elif [[ -s "${prefix}/root/.acme.sh/${sni}/fullchain.cer" ]]; then
    acme_pem="${prefix}/root/.acme.sh/${sni}/fullchain.cer"
  fi

  if [[ $mode == external ]]; then
    kind='外部证书'
  elif is_ip_host "$domain" || [[ -n $subject && $subject == "$issuer" ]]; then
    kind='自签证书'
  elif [[ $issuer == *"Let's Encrypt"* ]]; then
    if [[ -s $le_pem ]] && cmp -s "$cert" "$le_pem" && [[ -z $acme_pem || ! $(cmp -s "$cert" "$acme_pem"; echo $?) -eq 0 ]]; then
      kind="Certbot / Let's Encrypt"
    elif [[ -n $acme_pem ]] && cmp -s "$cert" "$acme_pem"; then
      kind="ACME / Let's Encrypt"
    elif [[ -d "${prefix}/root/.acme.sh/${sni}_ecc" || -d "${prefix}/root/.acme.sh/${sni}" ]]; then
      kind="ACME / Let's Encrypt"
    elif [[ -d "${prefix}/etc/letsencrypt/live/${sni}" ]]; then
      kind="Certbot / Let's Encrypt"
    else
      kind="Let's Encrypt"
    fi
  else
    local ca_name
    ca_name=$(sed -n 's/.*O[[:space:]]*=[[:space:]]*\([^,/]*\).*/\1/p' <<<"$issuer" | head -n1)
    if [[ -z $ca_name ]]; then
      ca_name=$(sed -n 's/.*CN[[:space:]]*=[[:space:]]*\([^,/]*\).*/\1/p' <<<"$issuer" | head -n1)
    fi
    kind="CA 证书${ca_name:+ ($ca_name)}"
  fi

  if [[ -n $end_str ]]; then
    end_ts=$(date -d "$end_str" +%s 2>/dev/null || printf '')
    now_ts=$(date +%s 2>/dev/null || printf '')
    if [[ $end_ts =~ ^[0-9]+$ && $now_ts =~ ^[0-9]+$ ]]; then
      days=$(( (end_ts - now_ts) / 86400 ))
      if ((days < 0)); then
        days_txt=$(paint 31 '已过期')
        short_days=$(paint 31 '证书已过期')
        DASH_CERT_WARN=1
      elif ((days <= 30)); then
        days_txt=$(paint 33 "剩 ${days} 天")
        short_days=$(paint 33 "证书剩${days}天")
        DASH_CERT_WARN=1
      else
        days_txt=$(paint 32 "有效 · 剩 ${days} 天")
        short_days=$(paint 32 "证书剩${days}天")
      fi
    fi
  fi
  if [[ -z $days_txt ]]; then
    if openssl x509 -in "$cert" -noout -checkend 0 >/dev/null 2>&1; then
      days_txt=$(paint 32 '有效')
      short_days=$(paint 32 '证书有效')
    else
      days_txt=$(paint 31 '已过期')
      short_days=$(paint 31 '证书已过期')
      DASH_CERT_WARN=1
    fi
  fi

  if [[ $mode != external ]] && ! is_ip_host "$domain"; then
    if [[ $DASH_CERT_AUTO_STATE == active ]]; then
      auto_suffix=" · $(paint 32 '自动续期')"
    fi
    if [[ $ST_CERT_RENEW_STATUS == failed ]]; then
      DASH_CERT_RENEW_FAILED=1
      DASH_CERT_WARN=1
      if [[ $ST_CERT_RENEW_TS =~ ^[0-9]+$ ]] && ((ST_CERT_RENEW_TS > 0)); then
        DASH_CERT_RENEW_TIME=$(TZ="$ST_TZ" date -d "@${ST_CERT_RENEW_TS}" '+%Y-%m-%d %H:%M' 2>/dev/null || printf '%s' "$ST_CERT_RENEW_TS")
      else
        DASH_CERT_RENEW_TIME='未知时间'
      fi
      DASH_CERT_RENEW_COUNT=${ST_CERT_RENEW_CNT:-1}
      DASH_CERT_RENEW_ERR=${ST_CERT_RENEW_ERR:-未知错误}
      auto_suffix=" · $(paint '1;31' '续期失败')"
      short_days=$(paint '1;31' '续期失败')
    fi
  fi
  DASH_CERT_SUMMARY="${kind} (${sni} · ${days_txt})${auto_suffix}"
  DASH_CERT_SHORT=$short_days
}

collect_dashboard_data() {
  DASH_CONFIG_JSON=''
  DASH_STATUS_JSON=''
  DASH_CERT_SUMMARY='未初始化'
  DASH_CERT_SHORT='未初始化'
  DASH_CERT_WARN=0
  DASH_REALITY_SNI='—'
  DASH_NODES_LINE1=''
  DASH_NODES_LINE2=''
  DASH_NODES_COMPACT=''
  DASH_PROFILE_NAME=''
  DASH_ARGO_PROFILE_NAME=''
  DASH_ARGO_IPS_FILE='/etc/vps-sub-meter/argo-ips.txt'

  if [[ -e $config_path ]]; then
    DASH_INITIALIZED=1
    DASH_STATUS_JSON=$(vsm status --json 2>/dev/null || true)
    DASH_CONFIG_JSON=$(vsm config show 2>/dev/null || true)
  else
    DASH_INITIALIZED=0
  fi

  collect_core_and_versions

  if ((DASH_INITIALIZED)) && [[ -n $DASH_STATUS_JSON ]]; then
    local -a st_fields=()
    mapfile -t st_fields < <(jq -r '
      (.address // ""),
      (.https_enabled // false),
      (.traffic.upload_bytes // 0),
      (.traffic.download_bytes // 0),
      (.traffic.total_used_bytes // 0),
      (.traffic.monthly_limit_bytes // 0),
      (.traffic.display_tz // "UTC"),
      (.traffic.next_reset_ts // 0),
      (.interface // "eth0"),
      (.generation.id // ""),
      ((.generation.direct_nodes // []) | length),
      (.argo_enabled // false),
      (.pending_changes // false),
      (.cert_renewal.status // ""),
      (.cert_renewal.attempted_at // 0),
      (.cert_renewal.consecutive_failures // 1),
      (.cert_renewal.error // "")
    ' <<<"$DASH_STATUS_JSON" 2>/dev/null || true)
    ST_HOST_ADDR=${st_fields[0]:-}
    ST_HTTPS_ON=${st_fields[1]:-false}
    ST_UP_B=${st_fields[2]:-0}
    ST_DOWN_B=${st_fields[3]:-0}
    ST_TOT_B=${st_fields[4]:-0}
    ST_LIM_B=${st_fields[5]:-0}
    ST_TZ=${st_fields[6]:-UTC}
    ST_RESET_TS=${st_fields[7]:-0}
    ST_IFACE=${st_fields[8]:-eth0}
    ST_GEN_ID=${st_fields[9]:-}
    ST_NODE_CNT=${st_fields[10]:-0}
    ST_ARGO_ON=${st_fields[11]:-false}
    ST_PENDING=${st_fields[12]:-false}
    ST_CERT_RENEW_STATUS=${st_fields[13]:-}
    ST_CERT_RENEW_TS=${st_fields[14]:-0}
    ST_CERT_RENEW_CNT=${st_fields[15]:-1}
    ST_CERT_RENEW_ERR=${st_fields[16]:-}
  fi

  if ((DASH_INITIALIZED)) && [[ -n $DASH_CONFIG_JSON ]]; then
    local -a cfg_fields=()
    mapfile -t cfg_fields < <(jq -r '
      (.profile_name // ""),
      (.argo.profile_name // ""),
      (.argo.preferred_ips_file // "/etc/vps-sub-meter/argo-ips.txt"),
      (.domain // "" | gsub("^\\s+|\\s+$"; "")),
      (.server.cert_mode // "auto"),
      (.server.http_fallback_port // 2080),
      (.argo.enabled // false),
      (.nodes.vless_reality_pqc.decoy_sni // ""),
      (.nodes.vless_reality_pqc.enabled // true),
      "\(.nodes.vless_reality_pqc.enabled)\t\(.nodes.vless_reality_pqc.port)",
      "\(.nodes.vless_xhttp_pqc.enabled)\t\(.nodes.vless_xhttp_pqc.port)",
      "\(.nodes.anytls_tcp.enabled)\t\(.nodes.anytls_tcp.port)",
      "\(.nodes.hysteria2_hop.enabled)\t\(.nodes.hysteria2_hop.port)\t\(.nodes.hysteria2_hop.hop_range // "")",
      "\(.nodes.tuic_bbr.enabled)\t\(.nodes.tuic_bbr.port)"
    ' <<<"$DASH_CONFIG_JSON" 2>/dev/null || true)

    DASH_PROFILE_NAME=${cfg_fields[0]:-}
    DASH_ARGO_PROFILE_NAME=${cfg_fields[1]:-}
    DASH_ARGO_IPS_FILE=${cfg_fields[2]:-/etc/vps-sub-meter/argo-ips.txt}
    CFG_DOMAIN=${cfg_fields[3]:-}
    CFG_CERT_MODE=${cfg_fields[4]:-auto}
    CFG_HTTP_PORT=${cfg_fields[5]:-2080}
    CFG_ARGO_ENABLED=${cfg_fields[6]:-false}
    CFG_REALITY_SNI=${cfg_fields[7]:-}
    CFG_REALITY_ON=${cfg_fields[8]:-true}

    detect_cert_summary

    if [[ -n $CFG_REALITY_SNI ]]; then
      if [[ $CFG_REALITY_ON == true ]]; then
        DASH_REALITY_SNI=$CFG_REALITY_SNI
      else
        DASH_REALITY_SNI="${CFG_REALITY_SNI} $(paint 2 '(停用)')"
      fi
    else
      DASH_REALITY_SNI='未设置'
    fi

    local n1 n2 n3 n4 n5 c1 c2 c3 c4 c5
    local e1 p1 e2 p2 e3 p3 e4 p4 h4 e5 p5
    IFS=$'\t' read -r e1 p1 <<<"${cfg_fields[9]:-false	?}"
    IFS=$'\t' read -r e2 p2 <<<"${cfg_fields[10]:-false	?}"
    IFS=$'\t' read -r e3 p3 <<<"${cfg_fields[11]:-false	?}"
    IFS=$'\t' read -r e4 p4 h4 <<<"${cfg_fields[12]:-false	?	}"
    IFS=$'\t' read -r e5 p5 <<<"${cfg_fields[13]:-false	?}"

    format_chip() {
      local en=$1 label=$2 port=$3 extra=${4-}
      if [[ $en == true ]]; then
        printf '%s:%s%s' "$label" "$(paint 36 "$port")" "${extra:+$(paint 2 "($extra)")}"
      else
        printf '%s' "$(paint 2 "${label}:${port}(停用)")"
      fi
    }
    format_short_chip() {
      local en=$1 label=$2 port=$3
      if [[ $en == true ]]; then
        printf '%s:%s' "$label" "$(paint 36 "$port")"
      else
        printf '%s' "$(paint 2 "${label}(停)")"
      fi
    }

    n1=$(format_chip "$e1" 'REALITY' "$p1")
    n2=$(format_chip "$e2" 'XHTTP' "$p2")
    n3=$(format_chip "$e3" 'AnyTLS' "$p3")
    n4=$(format_chip "$e4" 'Hy2' "$p4" "${h4:+跳$h4}")
    n5=$(format_chip "$e5" 'TUIC' "$p5")
    DASH_NODES_LINE1="${n1}  ${n2}  ${n3}"
    DASH_NODES_LINE2="${n4}  ${n5}"

    c1=$(format_short_chip "$e1" 'REALITY' "$p1")
    c2=$(format_short_chip "$e2" 'XHTTP' "$p2")
    c3=$(format_short_chip "$e3" 'AnyTLS' "$p3")
    c4=$(format_short_chip "$e4" 'Hy2' "$p4")
    c5=$(format_short_chip "$e5" 'TUIC' "$p5")
    DASH_NODES_COMPACT="${c1} ${c2} ${c3} ${c4} ${c5}"
  fi
}

format_iec_bytes() {
  local bytes=${1:-0}
  awk -v b="$bytes" 'BEGIN {
    if (b >= 1099511627776) printf "%.2f TiB", b/1099511627776;
    else if (b >= 1073741824) printf "%.2f GiB", b/1073741824;
    else if (b >= 1048576) printf "%.2f MiB", b/1048576;
    else if (b >= 1024) printf "%.2f KiB", b/1024;
    else printf "%.0f B", b;
  }'
}

format_ver_badge() {
  local cur=${1%% →*} svc=$2 has_upd=$3 latest=$4
  local pending=${1#"$cur"}
  local cur_disp upd_disp=''
  if [[ $cur == '未安装' || $cur == '已部署' || $cur == '未知' ]]; then
    cur_disp=$(paint 33 "$cur")
  else
    cur_disp="v${cur}"
  fi
  if ((has_upd)) && [[ -n $latest ]]; then
    upd_disp=" $(paint '1;33' "→ 新版 v${latest}")"
  elif [[ -z $version_bg_pid && -n $latest && $cur == "$latest" ]] && ((!version_check_incomplete)); then
    upd_disp=" $(paint 2 '(最新)')"
  fi
  printf '[%s] %s%s%s' "$svc" "$cur_disp" "$pending" "$upd_disp"
}

menu_entry_str() {
  local key=$1 label=$2 col=${3:-32} badge=${4-} formatted
  printf -v formatted '%2s.' "$key"
  if [[ -n $badge ]]; then
    printf '  %s %s %s' "$(paint "$col" "$formatted")" "$label" "$badge"
  else
    printf '  %s %s' "$(paint "$col" "$formatted")" "$label"
  fi
}

section_half_bar() {
  local title=$1 width=$2 fill
  calc_vis_width "$title"
  fill=$((width - VIS_W - 6))
  ((fill < 2)) && fill=2
  printf ' %s%s%s' "$(paint 2 '── ')" "$(paint '1;36' "$title")" "$(paint 2 " $(repeat_char '─' "$fill")")"
}

any_core_failed() {
  [[ $SVC_VSM_RAW == failed || $SVC_XRAY_RAW == failed || $SVC_SB_RAW == failed || $SVC_ARGO_RAW == failed ]]
}

any_component_update() {
  ((HAS_VSM_UPDATE || HAS_XRAY_UPDATE || HAS_SB_UPDATE || HAS_CF_UPDATE))
}

render_main_menu_body() {
  local w compact=${1:-0} title_right=''
  local badge_cert='' badge_apply='' badge_ops='' badge_upd=''

  if ((DASH_INITIALIZED)) && [[ $ST_PENDING == true ]]; then
    badge_apply=$(paint '1;33' '[待应用]')
  fi
  if ((DASH_CERT_WARN)); then
    badge_cert=$(paint '1;31' '[告警]')
  fi
  if any_core_failed; then
    badge_ops=$(paint '1;31' '[异常]')
  fi
  if any_component_update; then
    badge_upd=$(paint '1;33' '[有新版]')
  fi

  if "$interactive"; then
    w=$((TERM_COLS - 2))
    ((w > 116)) && w=116
    ((w < 46)) && w=46

    if ((HAS_VSM_UPDATE)); then
      title_right=$(paint '1;33' "★ 发现新版 v${LATEST_VSM_VER}")
    else
      title_right=$(paint 2 "v${CUR_VSM_VER:-?}")
    fi
    if [[ -n $version_bg_pid ]]; then
      title_right+="  $(paint 2 '检查更新中')"
    elif ((version_check_incomplete)); then
      title_right+="  $(paint 33 '更新检查未完成')"
    fi

    hr_line '━' '36'
    local title_left lw rw gap
    title_left="  $(paint '1;36' 'vps-sub-meter · 管理菜单')"
    if ((TERM_COLS >= 64)); then
      calc_vis_width "$title_left"; lw=$VIS_W
      calc_vis_width "$title_right"; rw=$VIS_W
      gap=$((w - lw - rw))
      if ((gap >= 2)); then
        printf '%s%*s%s\n' "$title_left" "$gap" '' "$title_right"
      else
        printf '%s  %s\n' "$title_left" "$title_right"
      fi
    else
      printf '%s  %s\n' "$title_left" "$title_right"
    fi
    hr_line '─' '2'

    if ((compact)); then
      # ── 紧凑单屏模式（80×24 及小终端，严格控制行数在一屏内） ──
      if ((DASH_INITIALIZED)) && [[ -n $DASH_CONFIG_JSON ]]; then
        local proto_short argo_tag=''
        if [[ $ST_HTTPS_ON == true ]]; then
          proto_short=$(paint 32 "HTTPS(${ST_HOST_ADDR})")
        else
          proto_short=$(paint 33 "HTTP(127.0.0.1:${CFG_HTTP_PORT})")
        fi
        if [[ $ST_ARGO_ON == true ]]; then
          argo_tag=" · Argo[${SVC_ARGO_STATE}]"
        fi
        printf '  %s %s  |  %s  |  %s\n' \
          "$(paint '1;36' "${DASH_PROFILE_NAME:-VPS 5Proto-PQC}")" \
          "$proto_short" "$DASH_CERT_SHORT" "SNI:${CFG_REALITY_SNI:-—}"
        printf '  %s %s\n' "$(paint 2 '节点:')" "$DASH_NODES_COMPACT"

        local lim_str reset_short
        lim_str=$( ((ST_LIM_B > 0)) && format_iec_bytes "$ST_LIM_B" || printf '不限' )
        reset_short=$(TZ="$ST_TZ" date -d "@${ST_RESET_TS}" '+%m-%d %H:%M' 2>/dev/null || printf '%s' "$ST_RESET_TS")
        printf '  %s %s/%s (↑%s ↓%s)  |  %s %s%s\n' \
          "$(paint 2 '流量:')" \
          "$(format_iec_bytes "$ST_TOT_B")" "$lim_str" \
          "$(format_iec_bytes "$ST_UP_B")" "$(format_iec_bytes "$ST_DOWN_B")" \
          "$(paint 2 '重置:')" "$reset_short" "$argo_tag"
      else
        printf '  %s\n' "$(paint '1;33' '尚未初始化部署，按 i 启动初始化向导（或选择 7 → 2）。')"
      fi
      printf '  %s vsm[%s] Xray[%s] sing-box[%s] cf[%s]\n' \
        "$(paint 2 '服务:')" "$SVC_VSM_STATE" "$SVC_XRAY_STATE" "$SVC_SB_STATE" "$SVC_ARGO_STATE"

      if ((DASH_INITIALIZED)); then
        if [[ $ST_PENDING == true ]]; then
          printf '  %s\n' "$(paint '1;33' '★ 有未应用配置：按 a 一键应用（或 7 → 1）')"
        elif ((DASH_CERT_RENEW_FAILED)); then
          printf '  %s\n' "$(paint '1;31' "! 证书续期失败 (连续 ${DASH_CERT_RENEW_COUNT} 次)：选「5. 域名与证书管理」查看")"
        elif any_core_failed; then
          printf '  %s\n' "$(paint '1;31' '! 存在异常停止的服务：选「8. 服务、日志与安全调优」检查')"
        fi
      fi
    else
      # ── 标准宽屏仪表盘 ──
      if ((DASH_INITIALIZED)) && [[ -n $DASH_CONFIG_JSON ]]; then
        local proto_label sub_name_disp argo_name_disp=''
        if [[ $ST_HTTPS_ON == true ]]; then
          proto_label=$(paint 32 "HTTPS (${ST_HOST_ADDR})")
        else
          proto_label=$(paint 33 "仅本机 HTTP (127.0.0.1:${CFG_HTTP_PORT})")
        fi
        sub_name_disp=$(paint '1;36' "${DASH_PROFILE_NAME:-VPS 5Proto-PQC}")
        if [[ -n $DASH_ARGO_PROFILE_NAME && $CFG_ARGO_ENABLED == true ]]; then
          argo_name_disp="  $(paint 2 'Argo:') $(paint 36 "$DASH_ARGO_PROFILE_NAME")"
        fi
        print_kv_pair '订阅名称' "${sub_name_disp}${argo_name_disp}" '证书形式' "$DASH_CERT_SUMMARY"
        print_kv_pair '订阅地址' "$proto_label" 'REALITY 伪装' "$(paint 36 "$DASH_REALITY_SNI")"
        print_kv_pair '主力端口' "$DASH_NODES_LINE1" '备用/UDP' "$DASH_NODES_LINE2"

        if [[ -n $DASH_STATUS_JSON ]]; then
          local lim_str traffic_str reset_disp batch_str argo_str
          lim_str=$( ((ST_LIM_B > 0)) && format_iec_bytes "$ST_LIM_B" || printf '不限' )
          traffic_str="$(format_iec_bytes "$ST_TOT_B") / ${lim_str} (↑$(format_iec_bytes "$ST_UP_B") ↓$(format_iec_bytes "$ST_DOWN_B"))"
          reset_disp=$(TZ="$ST_TZ" date -d "@${ST_RESET_TS}" '+%Y-%m-%d %H:%M' 2>/dev/null || printf '%s' "$ST_RESET_TS")
          print_kv_pair "流量 ($ST_IFACE)" "$traffic_str" '下次重置' "${reset_disp} (${ST_TZ})"

          batch_str=${ST_GEN_ID:+"${ST_GEN_ID} (${ST_NODE_CNT} 节点)"}
          batch_str=${batch_str:-$(paint 33 '未发布')}
          if [[ $ST_ARGO_ON == true ]]; then
            argo_str="已启用 [$SVC_ARGO_STATE]"
          else
            argo_str=$(paint 2 '未启用')
          fi
          print_kv_pair '当前批次' "$batch_str" 'Argo 隧道' "$argo_str"
        fi
      else
        printf '  %s\n' "$(paint '1;33' '尚未初始化部署，按 i 启动初始化向导（或选择「7 → 2. 初始化向导」）。')"
      fi

      hr_line '─' '2'
      local vsm_badge xray_badge sb_badge cf_badge
      vsm_badge=$(format_ver_badge "${CUR_VSM_VER:-?}" "$SVC_VSM_STATE" "$HAS_VSM_UPDATE" "$LATEST_VSM_VER")
      xray_badge=$(format_ver_badge "$XRAY_VERSION_LABEL" "$SVC_XRAY_STATE" "$HAS_XRAY_UPDATE" "$LATEST_XRAY_VER")
      sb_badge=$(format_ver_badge "$SB_VERSION_LABEL" "$SVC_SB_STATE" "$HAS_SB_UPDATE" "$LATEST_SB_VER")
      cf_badge=$(format_ver_badge "$CF_VERSION_LABEL" "$SVC_ARGO_STATE" "$HAS_CF_UPDATE" "$LATEST_CF_VER")
      print_kv_pair '控制面 vsm' "$vsm_badge" 'Xray 内核' "$xray_badge"
      print_kv_pair 'sing-box 内核' "$sb_badge" 'cloudflared' "$cf_badge"

      if ((DASH_INITIALIZED)); then
        if [[ $ST_PENDING == true ]]; then
          printf '  %s\n' "$(paint '1;33' '★ 配置待应用: 主配置与已发布批次不一致，按 a 一键应用（或选 7 → 1）')"
        fi
        if ((DASH_CERT_RENEW_FAILED)); then
          local err_disp=$DASH_CERT_RENEW_ERR
          ((${#err_disp} > 88)) && err_disp="${err_disp:0:85}..."
          printf '  %s\n' "$(paint '1;31' "! 证书续期失败 (${DASH_CERT_RENEW_TIME} · 连续 ${DASH_CERT_RENEW_COUNT} 次): ${err_disp}")"
        fi
        if any_core_failed; then
          printf '  %s\n' "$(paint '1;31' '! 检测到核心服务处于 failed 状态，请选「8 → 2. 服务状态与快捷重启」查看')"
        fi
      fi
    fi

    # ── 菜单区块（1–9 连续编号 + a/i/r/0 快捷操作） ──
    if ((TERM_COLS >= 88)); then
      local col_w=$((w / 2))
      local -a left_rows=(
        "$(section_half_bar '日常使用' "$col_w")"
        "$(menu_entry_str 1 '订阅与二维码')"
        "$(menu_entry_str 2 '订阅凭据管理 (Token)')"
        "$(menu_entry_str 3 '流量账期与校准')"
        "$(section_half_bar '节点与接入' "$col_w")"
        "$(menu_entry_str 4 '节点、端口与伪装')"
        "$(menu_entry_str 5 '域名与证书管理' 32 "$badge_cert")"
        "$(menu_entry_str 6 'Argo 隧道与优选 IP')"
        ""
      )
      local -a right_rows=(
        "$(section_half_bar '部署与维护' "$col_w")"
        "$(menu_entry_str 7 '部署、配置与诊断' 32 "$badge_apply")"
        "$(menu_entry_str 8 '服务、日志与安全调优' 32 "$badge_ops")"
        "$(menu_entry_str 9 '更新、模板与卸载' 32 "$badge_upd")"
        "$(section_half_bar '快捷操作' "$col_w")"
        "$(menu_entry_str a '一键应用配置' 33 "$badge_apply")"
        "$(menu_entry_str i '初始化 / 重新配置向导' 33)"
        "$(menu_entry_str r '刷新状态与检查更新' 36)"
        "$(menu_entry_str 0 '退出' 2)"
      )
      ((compact == 0)) && printf '\n' || hr_line '─' '2'
      local idx
      for ((idx = 0; idx < ${#left_rows[@]}; idx++)); do
        printf '%s%s\n' "$(pad_right "${left_rows[idx]}" "$col_w")" "${right_rows[idx]}"
      done
    elif ((TERM_COLS >= 76)); then
      local col_w=$((w / 2))
      local -a left_rows=(
        "$(section_half_bar '日常与节点' "$col_w")"
        "$(menu_entry_str 1 '订阅与二维码')"
        "$(menu_entry_str 2 '订阅凭据管理')"
        "$(menu_entry_str 3 '流量账期与校准')"
        "$(menu_entry_str 4 '节点、端口与伪装')"
        "$(menu_entry_str 5 '域名与证书管理' 32 "$badge_cert")"
        "$(menu_entry_str 6 'Argo 隧道与 IP')"
      )
      local -a right_rows=(
        "$(section_half_bar '部署、运维与快捷' "$col_w")"
        "$(menu_entry_str 7 '部署、配置与诊断' 32 "$badge_apply")"
        "$(menu_entry_str 8 '服务、日志与调优' 32 "$badge_ops")"
        "$(menu_entry_str 9 '更新、模板与卸载' 32 "$badge_upd")"
        "   $(paint 33 'a.') 一键应用  $(paint 33 'i.') 初始化"
        "   $(paint 36 'r.') 刷新状态  $(paint 2 '0.') 退出"
        ""
      )
      hr_line '─' '2'
      local idx
      for ((idx = 0; idx < ${#left_rows[@]}; idx++)); do
        printf '%s%s\n' "$(pad_right "${left_rows[idx]}" "$col_w")" "${right_rows[idx]}"
      done
    else
      menu_section '日常使用'
      menu_item 1 '订阅与二维码'
      menu_item 2 '订阅凭据管理 (Token)'
      menu_item 3 '流量账期与校准'
      menu_section '节点与接入'
      menu_item 4 '节点、端口与伪装'
      menu_item 5 "域名与证书管理${badge_cert:+ $badge_cert}"
      menu_item 6 'Argo 隧道与优选 IP'
      menu_section '部署与维护'
      menu_item 7 "部署、配置与诊断${badge_apply:+ $badge_apply}"
      menu_item 8 "服务、日志与安全调优${badge_ops:+ $badge_ops}"
      menu_item 9 "更新、模板与卸载${badge_upd:+ $badge_upd}"
      menu_section '快捷操作'
      menu_item a '一键应用配置' 33
      menu_item i '初始化 / 重新配置向导' 33
      menu_item r '刷新状态与检查更新' 36
      menu_item 0 '退出' 2
    fi
    hr_line '─' '2'
  else
    # ── 非交互模式（无 ANSI、无多余状态耗时，供测试和管道使用） ──
    menu_heading 'vps-sub-meter · 管理菜单'
    if [[ -e $config_path ]]; then
      vsm status
    else
      paint 33 '尚未初始化，按 i 或选择 7 → 2 开始部署。'
      printf '\n'
    fi
    menu_section '日常使用'
    menu_item 1 '订阅与二维码'
    menu_item 2 '订阅凭据管理 (Token)'
    menu_item 3 '流量账期与校准'
    menu_section '节点与接入'
    menu_item 4 '节点、端口与伪装'
    menu_item 5 '域名与证书管理'
    menu_item 6 'Argo 隧道与优选 IP'
    menu_section '部署与维护'
    menu_item 7 '部署、配置与诊断'
    menu_item 8 '服务、日志与安全调优'
    menu_item 9 '更新、模板与卸载'
    menu_section '快捷操作'
    menu_item a '一键应用配置'
    menu_item i '初始化 / 重新配置向导'
    menu_item 0 '退出'
  fi
}

render_main_menu() {
  local compact=0 frame=''
  refresh_term_size
  LAST_RAW_COLS=$RAW_TERM_COLS
  LAST_RAW_LINES=$RAW_TERM_LINES
  ((TERM_LINES < 30 || TERM_COLS < 88)) && compact=1

  if "$interactive"; then
    frame=$(render_main_menu_body "$compact")
    printf '\033[H\033[2J\033[3J%s\n' "$frame"
  else
    render_main_menu_body "$compact"
  fi
}

# 返回码: 0=已选中, 1=退出(0或EOF), 2=重绘, 3=手动刷新(r)
read_main_choice() {
  local rc settle prev_r prev_c
  while true; do
    paint '1;33' '请输入编号（1–9 / a 应用 / i 初始化 / r 刷新 / 0 退出）' >&2
    printf ': ' >&2
    while true; do
      winch_resized=0
      IFS= read -r -t 0.5 answer
      rc=$?
      if ((rc == 0)); then
        answer=${answer#"${answer%%[![:space:]]*}"}
        answer=${answer%"${answer##*[![:space:]]}"}
        case ${answer,,} in
          0) return 1 ;;
          r) return 3 ;;
          a|i) answer=${answer,,}; return 0 ;;
          [1-9]) return 0 ;;
        esac
        printf '\n请输入 0–9 或快捷字母 a / i / r。\n' >&2
        break
      elif ((rc == 1)); then
        return 1
      else
        if finish_version_check; then return 2; fi
        if query_raw_term_size && ((RAW_TERM_LINES != LAST_RAW_LINES || RAW_TERM_COLS != LAST_RAW_COLS)); then
          settle=0
          prev_r=$RAW_TERM_LINES
          prev_c=$RAW_TERM_COLS
          while ((settle < 3)); do
            sleep 0.12
            if query_raw_term_size && ((RAW_TERM_LINES == prev_r && RAW_TERM_COLS == prev_c)); then
              break
            fi
            prev_r=$RAW_TERM_LINES
            prev_c=$RAW_TERM_COLS
            ((settle += 1))
          done
          winch_resized=0
          return 2
        fi
        winch_resized=0
      fi
    done
  done
}

# ── 公共配置与节点辅助 ──

ask_node_port() {
  local config=$1 node=$2 name port
  local -n options=$3
  name=$(jq -er --arg node "$node" '.nodes[$node].name' <<<"$config") || return 1
  port=$(jq -er --arg node "$node" '.nodes[$node].port' <<<"$config") || return 1
  ask_port "$name 端口（443 或 1024–65535）" "$port" node || return 1
  options+=("--port=$node=$answer")
}

load_direct_nodes() {
  local node_ids
  node_ids=$(vsm config nodes "$@" | jq -r '.[].id') || return 1
  [[ -n $node_ids ]] || return 1
  mapfile -t direct_nodes <<<"$node_ids"
}

print_port_conflicts() {
  jq -r '.plan.listeners[] | select(.probe_status == "occupied_external")
    | "端口已占用：\(.bind):\(.port)/\(.transport)（\(.purpose)）"' <<<"$1" >&2
}

# ── 1. 订阅与二维码 ──

show_subscription_qr_flow() {
  local token_name=${1-} force_argo=${2-0}
  local links selection=()
  if [[ -n $token_name ]]; then
    selection=(--token-name "$token_name")
  fi
  if ! links=$(vsm sub --json "${selection[@]}"); then
    pause_if_interactive
    return 1
  fi
  jq -r '"\n直连订阅", (.direct | to_entries[] | "  \(.key): \(.value)"),
    (if .argo then "\nArgo 订阅", (.argo | to_entries[] | "  \(.key): \(.value)") else empty end)' <<<"$links" || return 1
  local qr_source=direct sb_label='sing-box'
  if ((force_argo)); then
    if ! jq -e '.argo != null' >/dev/null <<<"$links"; then
      printf 'Argo 隧道订阅尚未启用。\n' >&2
      pause_if_interactive
      return 1
    fi
    selection+=(--argo)
    qr_source=argo
  elif jq -e '.argo != null' >/dev/null <<<"$links"; then
    menu_section '二维码订阅来源'
    menu_item 1 '直连'
    menu_item 2 'Argo 隧道'
    menu_item 0 '返回上一级'
    choose 2 '选择订阅来源' 0 || return 0
    if [[ $answer == 2 ]]; then
      selection+=(--argo)
      qr_source=argo
    fi
  fi
  if ! jq -e --arg src "$qr_source" '.[$src].sing_box != null' >/dev/null <<<"$links"; then
    sb_label='sing-box（当前未启用）'
  fi
  menu_section '二维码格式'
  menu_item 1 '通用智能订阅 (推荐)'
  menu_item 2 'Clash / Mihomo'
  menu_item 3 "$sb_label"
  menu_item 4 'Shadowrocket'
  menu_item 0 '返回上一级'
  choose 4 '选择客户端格式' 0 || return 0
  case $answer in
    1) selection+=(--qr-format universal) ;;
    2) selection+=(--qr) ;;
    3) selection+=(--qr-format sing-box) ;;
    4) selection+=(--qr-format shadowrocket) ;;
  esac
  local rc=0
  vsm sub "${selection[@]}" || rc=$?
  pause_if_interactive
  return "$rc"
}

pick_token_name() {
  local title=$1 allow_default_only=${2:-1} purpose=${3:-active}
  local list total=0 i name masked is_def
  list=$(vsm token list --json) || return 1
  local -a names=() masks=() defs=()
  while IFS=$'\t' read -r name masked is_def; do
    [[ -n $name ]] || continue
    names+=("$name")
    masks+=("$masked")
    defs+=("$is_def")
  done < <(jq -r --arg purpose "$purpose" '.[] | select((.status // "active") == "active" or ($purpose == "revoke" and .status == "pending")) | [.name, .masked, (if .default then "默认" elif .status == "pending" then "待断连" else "" end)] | @tsv' <<<"$list")

  total=${#names[@]}
  if ((total == 0)); then
    printf '暂无可用订阅凭据。\n' >&2
    pause_if_interactive
    return 1
  fi
  if ((allow_default_only == 0 && total == 1)); then
    printf '不能吊销最后一个凭据，请使用轮换功能。\n' >&2
    pause_if_interactive
    return 1
  fi

  menu_section "$title"
  for ((i = 0; i < total; i++)); do
    local label="${names[i]}  ${masks[i]}"
    if [[ -n ${defs[i]} ]]; then
      local tag_color=32
      [[ ${defs[i]} == '待断连' ]] && tag_color=33
      label+="  ($(paint "$tag_color" "${defs[i]}"))"
    fi
    menu_item "$((i + 1))" "$label"
  done
  menu_item 0 '返回上一级'
  choose "$total" '选择凭据编号' 0 || return 1
  picked_token_name=${names[answer - 1]}
}

menu_subscriptions() {
  require_initialized || return 1
  local current profile_name argo_profile_name argo_enabled candidate base_rev rc picked_token_name=''
  while true; do
    rc=0
    menu_heading '主菜单 › 订阅与二维码'
    current=$(vsm config show) || { pause_if_interactive '按回车返回主菜单'; return 1; }
    profile_name=$(jq -r '.profile_name // "VPS 5Proto-PQC"' <<<"$current")
    argo_profile_name=$(jq -r '.argo.profile_name // "Argo TCP"' <<<"$current")
    argo_enabled=$(jq -r '.argo.enabled // false' <<<"$current")
    printf '  当前订阅名称: 直连=%s' "$profile_name" >&2
    if [[ $argo_enabled == true ]]; then
      printf '  |  Argo=%s' "$argo_profile_name" >&2
    fi
    printf '\n\n' >&2
    menu_item 1 '默认凭据订阅链接与二维码（含通用订阅）'
    menu_item 2 '按订阅凭据查看订阅与二维码（列表点选）'
    menu_item 3 '修改订阅名称（用于客户端显示与下载文件名）'
    menu_item 0 '返回主菜单'
    choose 3 '选择订阅操作' 0 || return 0
    case $answer in
      1)
        show_subscription_qr_flow '' 0 || true
        ;;
      2)
        if pick_token_name '选择订阅凭据' 1; then
          show_subscription_qr_flow "$picked_token_name" 0 || true
        fi
        ;;
      3)
        local new_name new_argo_name prep_args=()
        ask '直连订阅名称（0 返回）' "$profile_name" || continue
        new_name=$answer
        [[ -n $new_name ]] && prep_args+=(--profile-name "$new_name")
        if [[ $argo_enabled == true ]]; then
          ask 'Argo 订阅名称（0 返回）' "$argo_profile_name" || continue
          new_argo_name=$answer
          [[ -n $new_argo_name ]] && prep_args+=(--argo-profile-name "$new_argo_name")
        fi
        if [[ ${#prep_args[@]} -eq 0 ]]; then
          continue
        fi
        if ! candidate=$(vsm config prepare "${prep_args[@]}"); then
          pause_if_interactive
          continue
        fi
        base_rev=$(jq -r '.base_revision // ""' <<<"$candidate") || return 1
        confirm '确认更新订阅名称并立即生效' 1 || continue
        jq -c '.config' <<<"$candidate" | vsm config apply --if-revision "$base_rev" || rc=$?
        pause_if_interactive
        ;;
    esac
  done
}

# ── 2. 订阅凭据管理 (Token) ──

menu_tokens() {
  require_initialized || return 1
  local list rc state isolated supported installed pending official_installed picked_token_name='' max_choice=5
  while true; do
    rc=0
    max_choice=5
    menu_heading '主菜单 › 订阅凭据管理 (Token)'
    if ! list=$(vsm token list --json); then
      pause_if_interactive '按回车返回主菜单'
      return 1
    fi
    if ! state=$(vsm token status); then
      pause_if_interactive '按回车返回主菜单'
      return 1
    fi
    read -r isolated supported installed pending official_installed < <(jq -r '[.isolated, .supported, .cores_installed, (.pending_revocations // false), (.official_cores_installed // true)] | @tsv' <<<"$state")
    if [[ $isolated == true ]]; then
      printf '%s\n' '  独立节点凭据已启用。吊销会断开该订阅的节点连接。'
    else
      printf '%s\n' "  当前共用节点凭据。可仅停用下载链接，也可换钥并断开全部共享连接。（支持精确断连的代理内核 Xray + sing-box: $([[ $installed == true ]] && printf '已安装' || printf '未安装')）"
    fi
    if [[ $pending == true ]]; then
      printf '  %s\n' "$(paint 33 '注意：存在待完成断连的订阅，请通过「3. 吊销指定凭据」重试以完成断连。')"
    fi
    printf '  %-4s %-18s %-14s %s\n' '编号' '凭据名称' '脱敏值' '状态'
    jq -r 'to_entries[] | "  \(.key + 1).\t\(.value.name)\t\(.value.masked)\t\(if .value.status == "pending" then "待断连" elif .value.status == "revoked" then "已吊销" elif .value.default then "默认" else "有效" end)"' <<<"$list" \
      | awk -F'\t' '{ printf "  %-4s %-18s %-14s %s\n", $1, $2, $3, $4 }' || {
      pause_if_interactive '按回车返回主菜单'
      return 1
    }
    printf '\n'
    menu_item 1 '新增订阅凭据'
    menu_item 2 '仅轮换默认订阅链接'
    menu_item 3 '吊销指定凭据（列表点选）'
    if [[ $isolated == true ]]; then
      menu_item 4 '关闭独立节点凭据并切回官方内核'
    else
      menu_item 4 '启用独立节点凭据'
    fi
    menu_item 5 '安装 / 更新支持断连的代理内核（Xray + sing-box）'
    if [[ $isolated != true && $root == / && -d /usr/local/lib/vps-sub-meter/revocable ]]; then
      menu_item 6 '清理已安装的支持断连代理内核（切回常规升级）'
      max_choice=6
    fi
    menu_item 0 '返回主菜单'
    choose "$max_choice" '选择凭据操作' 0 || return 0
    case $answer in
      1)
        if [[ $isolated == true ]]; then
          confirm '新增独立凭据需要应用节点配置，代理连接会短暂重连' 1 || continue
        fi
        ask '新订阅凭据名称（0 返回）' || continue
        [[ -n $answer ]] || continue
        vsm token add -- "$answer" || rc=$?
        pause_if_interactive
        ;;
      2)
        confirm '确认轮换默认凭据，旧订阅链接将失效' 2 || continue
        vsm token rotate || rc=$?
        pause_if_interactive
        ;;
      3)
        if [[ $isolated == true ]]; then
          if pick_token_name '选择要吊销的凭据' 1 revoke; then
            confirm "确认吊销「${picked_token_name}」，停止下载并断开该订阅的节点连接" 2 || continue
            vsm token revoke -- "$picked_token_name" || rc=$?
            pause_if_interactive
          fi
        elif pick_token_name '选择要吊销的凭据' 0 revoke; then
          local other_valid
          other_valid=$(jq --arg name "$picked_token_name" '[.[] | select((.status // "active") == "active" and .name != $name)] | length' <<<"$list") || {
            printf '无法读取订阅凭据列表。\n' >&2
            pause_if_interactive
            continue
          }
          menu_section '选择吊销方式'
          menu_item 1 '吊销并断开全部共享连接'
          menu_item 2 '仅停用下载链接'
          menu_item 0 '返回'
          choose 2 '选择吊销方式' 0 || continue
          case $answer in
            1)
              confirm "确认吊销「${picked_token_name}」并断开全部共享连接？其他有效订阅 ${other_valid} 个。所有共享用户会掉线，其他用户须刷新原订阅，已手动导入的节点须重新导入" 2 || continue
              vsm token revoke --disconnect-all -- "$picked_token_name" || rc=$?
              ;;
            2)
              confirm "确认吊销「${picked_token_name}」，仅停用下载链接；已导入的旧节点仍可继续使用" 2 || continue
              vsm token revoke -- "$picked_token_name" || rc=$?
              ;;
          esac
          pause_if_interactive
        fi
        ;;
      4)
        if [[ $isolated == true ]]; then
          if [[ $pending == true ]]; then
            printf '%s\n' '存在待完成断连的订阅，请先通过「3. 吊销指定凭据」完成断连后再关闭。'
          elif confirm '关闭会轮换全部共享节点凭据、切回官方内核并短暂重启代理，所有有效订阅需重新刷新，确认继续' 2; then
            if [[ $root == / && $official_installed != true && -f $script_dir/cores.sh ]]; then
              local needed_cores
              needed_cores=$(vsm plan --json 2>/dev/null | jq -r '[.required_cores[] | select(.enabled and (.name == "xray" or .name == "sing-box")) | .name] | join(",")' 2>/dev/null || printf 'xray,sing-box')
              [[ -n $needed_cores ]] || needed_cores='none'
              if [[ $needed_cores != none ]]; then
                bash "$script_dir/cores.sh" ensure --cores "$needed_cores" || rc=$?
              fi
            fi
            if ((rc == 0)); then
              if vsm token isolate --off --yes; then
                collect_core_and_versions
                if [[ $root == / && -d /usr/local/lib/vps-sub-meter/revocable ]] \
                  && confirm '是否同时清理不再使用的支持断连代理内核目录（清理后常规升级不再下载该内核包）' 1; then
                  rm -rf -- /usr/local/lib/vps-sub-meter/revocable
                fi
              else
                rc=$?
              fi
            fi
          else
            continue
          fi
        elif [[ $supported != true ]]; then
          printf '%s\n' '当前 Argo 入站不在支持范围。独立模式支持 Xray VLESS WS。'
        elif [[ $installed != true ]]; then
          printf '%s\n' '请先安装支持断连的代理内核（Xray + sing-box）。'
        elif confirm '切换会替换旧共享凭据，并短暂重启代理。请准备刷新已有订阅，确认继续' 2; then
          if vsm token isolate --yes; then
            collect_core_and_versions
          else
            rc=$?
          fi
        else
          continue
        fi
        pause_if_interactive
        ;;
      5)
        if [[ $root != / || ! -x $script_dir/revocable-cores.sh ]]; then
          printf '%s\n' '请使用签名发布包安装代理内核。'
        elif confirm '确认下载并校验支持断连的代理内核（Xray + sing-box）' 1; then
          if bash "$script_dir/revocable-cores.sh"; then
            if [[ $isolated == true ]] && confirm '检测到已启用独立节点凭据，是否立即执行 vsm apply 切换到新版代理内核' 1; then
              if vsm apply; then
                collect_core_and_versions
              else
                rc=$?
              fi
            fi
          else
            rc=$?
          fi
        else
          continue
        fi
        pause_if_interactive
        ;;
      6)
        if [[ $isolated != true && $root == / && -d /usr/local/lib/vps-sub-meter/revocable ]] \
          && [[ $(vsm token status 2>/dev/null | jq -r '.isolated // false' 2>/dev/null || printf 'false') != true ]]; then
          if confirm '确认清理 /usr/local/lib/vps-sub-meter/revocable（启用独立凭据前可随时重新安装）' 2; then
            rm -rf -- /usr/local/lib/vps-sub-meter/revocable
          else
            continue
          fi
          pause_if_interactive
        fi
        ;;
    esac
  done
}

# ── 3. 流量账期与校准 ──

menu_traffic() {
  require_initialized || return 1
  local current settings quota day time reset_tz display_tz upload download args rc
  while true; do
    args=()
    rc=0
    menu_heading '主菜单 › 流量账期与校准'
    if current=$(vsm config show 2>/dev/null); then
      settings=$(jq -r '.traffic | [.monthly_gb, .reset_day, .reset_time, .reset_tz, .display_tz] | @tsv' <<<"$current")
      IFS=$'\t' read -r quota day time reset_tz display_tz <<<"$settings"
      printf '  当前账期: 月额度 %s GiB · 每月 %s 日 %s (%s) · 显示时区 %s\n' \
        "$quota" "$day" "$time" "$reset_tz" "$display_tz" >&2
    fi
    if [[ -n $DASH_STATUS_JSON ]] || DASH_STATUS_JSON=$(vsm status --json 2>/dev/null || true); then
      if [[ -n $DASH_STATUS_JSON ]]; then
        local up_b down_b tot_b lim_b
        read -r up_b down_b tot_b lim_b < <(jq -r '[(.traffic.upload_bytes // 0), (.traffic.download_bytes // 0), (.traffic.total_used_bytes // 0), (.traffic.monthly_limit_bytes // 0)] | @tsv' <<<"$DASH_STATUS_JSON" 2>/dev/null || printf '0\t0\t0\t0')
        printf '  本期已用: 总计 %s / %s (↑ %s · ↓ %s)\n' \
          "$(format_iec_bytes "$tot_b")" \
          "$( ((lim_b > 0)) && format_iec_bytes "$lim_b" || printf '不限' )" \
          "$(format_iec_bytes "$up_b")" "$(format_iec_bytes "$down_b")" >&2
      fi
    fi
    printf '\n' >&2
    menu_item 1 '设置月额度、重置日程与时区'
    menu_item 2 '手动校准已用上传和下载流量'
    menu_item 3 '立即保存当前流量账本到磁盘'
    menu_item 0 '返回主菜单'
    choose 3 '选择流量操作' 0 || return 0
    case $answer in
      1)
        current=$(vsm config show) || { pause_if_interactive; continue; }
        settings=$(jq -r '.traffic | [.monthly_gb, .reset_day, .reset_time, .reset_tz, .display_tz] | @tsv' <<<"$current") || return 1
        IFS=$'\t' read -r quota day time reset_tz display_tz <<<"$settings"
        ask '月流量上限 (GiB，0.0 表示不限)' "$quota" || continue
        [[ $answer == "$quota" ]] || args+=("--monthly-gib=$answer")
        ask '每月重置日 (1-31)' "$day" || continue
        [[ $answer == "$day" ]] || args+=("--reset-day=$answer")
        ask '重置时间 (HH:MM)' "$time" || continue
        [[ $answer == "$time" ]] || args+=("--reset-time=$answer")
        ask '重置时区 (IANA，如 Asia/Shanghai)' "$reset_tz" || continue
        [[ $answer == "$reset_tz" ]] || args+=("--reset-tz=$answer")
        ask '显示时区 (IANA，如 Asia/Shanghai)' "$display_tz" || continue
        [[ $answer == "$display_tz" ]] || args+=("--display-tz=$answer")
        if [[ ${#args[@]} -eq 0 ]]; then
          printf '流量设置未修改\n'
          pause_if_interactive
          continue
        fi
        confirm '确认保存流量设置' 2 || continue
        vsm traffic configure "${args[@]}" || rc=$?
        DASH_STATUS_JSON=$(vsm status --json 2>/dev/null || true)
        pause_if_interactive
        ;;
      2)
        ask '已用客户端上传 (GiB，清零请输入 0.0)' || continue
        upload=$answer
        ask '已用客户端下载 (GiB，清零请输入 0.0)' || continue
        download=$answer
        confirm '确认覆盖本期已用上传和下载流量' 2 || continue
        vsm traffic set -- "$upload" "$download" || rc=$?
        DASH_STATUS_JSON=$(vsm status --json 2>/dev/null || true)
        pause_if_interactive
        ;;
      3)
        confirm '确认立即保存流量账本' 2 || continue
        vsm traffic checkpoint || rc=$?
        pause_if_interactive
        ;;
    esac
  done
}

# ── 4. 节点、端口与伪装 ──

apply_candidate_with_cores() {
  local candidate=$1 confirm_msg=$2 default_ans=${3:-1}
  local base_rev needed_cores rc=0
  base_rev=$(jq -r '.base_revision // ""' <<<"$candidate") || return 1
  needed_cores=$(jq -r 'if .plan then ([.plan.required_cores[] | select(.enabled and (.name == "xray" or .name == "sing-box")) | .name] | join(",")) else "xray,sing-box" end' <<<"$candidate") || needed_cores='xray,sing-box'
  [[ -n $needed_cores ]] || needed_cores='none'
  print_port_conflicts "$candidate" || return 1
  confirm "$confirm_msg" "$default_ans" || return 10
  if [[ $root == / && $needed_cores != none ]]; then
    "$script_dir/cores.sh" ensure --cores "$needed_cores" || rc=$?
  fi
  if ((rc == 0)); then
    jq -c '.config' <<<"$candidate" | vsm config apply --if-revision "$base_rev" || rc=$?
  fi
  return "$rc"
}

manage_ports_submenu() {
  local current node description index candidate port_args rc direct_nodes=()
  while true; do
    direct_nodes=()
    load_direct_nodes || return 1
    index=1
    port_args=(--ports=keep)
    rc=0
    menu_heading '主菜单 › 节点、端口与伪装 › 修改单个节点端口'
    current=$(vsm config show) || { pause_if_interactive; return 1; }
    for node in "${direct_nodes[@]}"; do
      description=$(jq -r --arg node "$node" \
        '.nodes[$node] | "\(.name)  \(.port)\(if .enabled then "" else "（已停用）" end)"' <<<"$current") || return 1
      menu_item "$index" "$description"
      ((index += 1))
    done
    menu_item 0 '返回上一级'
    choose "$((index - 1))" '选择要修改端口的节点' 0 || return 0
    ask_node_port "$current" "${direct_nodes[answer - 1]}" port_args || continue
    if ! candidate=$(vsm config prepare "${port_args[@]}"); then
      pause_if_interactive
      continue
    fi
    menu_section '端口预览'
    jq -r '.config.nodes[] | "  \(.name): \(.port)"' <<<"$candidate" || return 1
    if jq -e --argjson current "$current" '.config.nodes == $current.nodes' >/dev/null <<<"$candidate"; then
      printf '节点端口未修改。\n'
      pause_if_interactive
      continue
    fi
    local base_rev=''
    base_rev=$(jq -r '.base_revision // ""' <<<"$candidate") || return 1
    confirm '确认应用节点端口并更新订阅' 2 || continue
    jq -c '.config' <<<"$candidate" | vsm config apply --if-revision "$base_rev" || rc=$?
    pause_if_interactive
  done
}

menu_nodes() {
  require_initialized || return 1
  local current node_rows candidate base_rev rc
  while true; do
    rc=0
    menu_heading '主菜单 › 节点、端口与伪装'
    current=$(vsm config show) || { pause_if_interactive '按回车返回主菜单'; return 1; }
    local -a node_ids=() node_names=() node_enabled=() node_ports=() node_engines=()
    mapfile -t node_rows < <(vsm config nodes | jq -r '.[] | [.id, .name, .engine, .enabled, .port] | @tsv')
    local row nid nname neng nen nport extra
    local hop_range decoy_sni
    hop_range=$(jq -r '.nodes.hysteria2_hop.hop_range // ""' <<<"$current")
    decoy_sni=$(jq -r '.nodes.vless_reality_pqc.decoy_sni // "未设置"' <<<"$current")
    printf '  %-4s %-20s %-10s %-8s %s\n' '编号' '节点名称' '内核' '状态' '端口 / 附加参数'
    local idx=0
    for row in "${node_rows[@]}"; do
      IFS=$'\t' read -r nid nname neng nen nport <<<"$row"
      node_ids+=("$nid")
      node_names+=("$nname")
      node_engines+=("$neng")
      node_enabled+=("$nen")
      node_ports+=("$nport")
      extra=''
      [[ $nid == hysteria2_hop && -n $hop_range ]] && extra=" (跳跃 ${hop_range})"
      [[ $nid == vless_reality_pqc ]] && extra=" (伪装 ${decoy_sni})"
      local st_label
      st_label=$([[ $nen == true ]] && paint 32 '启用' || paint 2 '停用')
      printf '  %-4s %-20s %-10s %s    %s%s\n' \
        "$((idx + 1))." "$nname" "$neng" "$st_label" "$nport" "$extra"
      ((idx += 1))
    done
    printf '\n'
    menu_item 1 '启用 / 停用单个节点'
    menu_item 2 '切换协议预设（双核五节点 / Xray 单核 / sing-box 单核）'
    menu_item 3 '修改单个节点端口'
    menu_item 4 '一键重置端口（模板默认 / 重新随机分配）'
    menu_item 5 '修改 REALITY 伪装域名 (decoy_sni)'
    menu_item 0 '返回主菜单'
    choose 5 '选择节点操作' 0 || return 0
    case $answer in
      1)
        menu_section '选择要切换状态的节点'
        local i
        for ((i = 0; i < ${#node_ids[@]}; i++)); do
          local action_hint
          action_hint=$([[ ${node_enabled[i]} == true ]] && printf '当前启用 → 点击停用' || printf '当前停用 → 点击启用')
          menu_item "$((i + 1))" "${node_names[i]} (${action_hint})"
        done
        menu_item 0 '返回上一级'
        choose "${#node_ids[@]}" '选择节点编号' 0 || continue
        local sel_idx=$((answer - 1))
        local sel_id=${node_ids[sel_idx]}
        local flag_arg
        if [[ ${node_enabled[sel_idx]} == true ]]; then
          flag_arg="--disable-node=$sel_id"
        else
          flag_arg="--enable-node=$sel_id"
        fi
        if ! candidate=$(vsm config prepare "$flag_arg" --ports=keep); then
          pause_if_interactive
          continue
        fi
        menu_section '变更预览'
        jq -r '.config.nodes[] | "  \(.name): \(if .enabled then "启用" else "停用" end) (端口 \(.port))"' <<<"$candidate" || return 1
        apply_candidate_with_cores "$candidate" "确认切换节点「${node_names[sel_idx]}」状态并应用" 1 || rc=$?
        ((rc == 10)) && continue
        pause_if_interactive
        ;;
      2)
        menu_section '选择协议与内核预设'
        menu_item 1 '完整五节点双核 (full: Xray + sing-box)'
        menu_item 2 'Xray 单核 (xray-only: REALITY + XHTTP PQC)'
        menu_item 3 'sing-box 单核 (singbox-only: AnyTLS + Hy2 + TUIC)'
        menu_item 0 '返回上一级'
        choose 3 '选择预设方案' 0 || continue
        local preset_name=''
        case $answer in
          1) preset_name=full ;;
          2) preset_name=xray-only ;;
          3) preset_name=singbox-only ;;
        esac
        if ! candidate=$(vsm config prepare "--preset=$preset_name" --ports=keep); then
          pause_if_interactive
          continue
        fi
        menu_section '预设预览'
        jq -r '"  需要内核：\([.plan.required_cores[] | select(.enabled) | .name] | join(", "))",
          (.config.nodes[] | "  \(.name): \(if .enabled then "启用" else "停用" end) (端口 \(.port))")' <<<"$candidate" || return 1
        apply_candidate_with_cores "$candidate" "确认切换到预设「${preset_name}」并应用" 1 || rc=$?
        ((rc == 10)) && continue
        pause_if_interactive
        ;;
      3)
        manage_ports_submenu || true
        ;;
      4)
        menu_section '一键重置端口方案'
        menu_item 1 '使用模板默认端口 (443 / 2053 / 2083 / 34443 / 2096)'
        menu_item 2 '重新随机分配端口 (REALITY 优先 443，其余 20000–29999)'
        menu_item 0 '返回上一级'
        choose 2 '选择重置方式' 0 || continue
        local port_mode
        port_mode=$([[ $answer == 1 ]] && printf 'defaults' || printf 'random')
        if ! candidate=$(vsm config prepare "--ports=$port_mode"); then
          pause_if_interactive
          continue
        fi
        menu_section '端口预览'
        jq -r '.config.nodes[] | "  \(.name): \(.port)"' <<<"$candidate" || return 1
        base_rev=$(jq -r '.base_revision // ""' <<<"$candidate") || return 1
        confirm '确认应用新的节点端口并更新订阅' 2 || continue
        jq -c '.config' <<<"$candidate" | vsm config apply --if-revision "$base_rev" || rc=$?
        pause_if_interactive
        ;;
      5)
        ask '输入新的 REALITY 伪装域名 (decoy_sni，0 返回)' "$decoy_sni" || continue
        local new_sni=$answer
        [[ -n $new_sni ]] || continue
        if candidate=$(vsm config prepare "--decoy-sni=$new_sni" --ports=keep 2>/dev/null); then
          base_rev=$(jq -r '.base_revision // ""' <<<"$candidate") || return 1
          printf '  新伪装域名: %s\n' "$new_sni"
          confirm '确认修改 REALITY 伪装域名并应用订阅' 1 || continue
          jq -c '.config' <<<"$candidate" | vsm config apply --if-revision "$base_rev" || rc=$?
        else
          # 兼容尚未升级 --decoy-sni 参数的旧版 vsm 二进制
          local snapshot updated
          snapshot=$(vsm config show --with-revision) || { pause_if_interactive; continue; }
          base_rev=$(jq -r '.base_revision' <<<"$snapshot") || return 1
          updated=$(jq -c --arg sni "$new_sni" '.config | .nodes.vless_reality_pqc.decoy_sni = $sni' <<<"$snapshot") || return 1
          printf '  新伪装域名: %s\n' "$new_sni"
          confirm '确认修改 REALITY 伪装域名并应用订阅' 1 || continue
          vsm config apply --if-revision "$base_rev" <<<"$updated" || rc=$?
        fi
        pause_if_interactive
        ;;
    esac
  done
}

# ── 5. 域名与证书管理（合并原 6 + 12） ──

menu_domain_cert() {
  require_initialized || return 1
  local config cur_domain cur_mode sni acme_port https_port email ext_cert ext_key candidate base_rev mode cert_src rc
  while true; do
    email=''
    ext_cert=''
    ext_key=''
    rc=0
    menu_heading '主菜单 › 域名与证书管理'
    config=$(vsm config show) || { pause_if_interactive '按回车返回主菜单'; return 1; }
    cur_domain=$(jq -r '.domain | gsub("^\\s+|\\s+$"; "")' <<<"$config") || return 1
    cur_mode=$(jq -r '.server.cert_mode // "auto"' <<<"$config") || return 1
    acme_port=$(jq -r '.server.acme_port' <<<"$config") || return 1
    https_port=$(jq -r '.server.https_port' <<<"$config") || return 1
    if is_ip_host "$cur_domain" || [[ $cur_mode == ip ]]; then
      sni='www.bing.com'
      printf '  当前模式: 纯 IP 模式（明文 HTTP 本机订阅 · 自签 SNI=%s）\n' "$sni" >&2
    elif [[ $cur_mode == external ]]; then
      sni=$cur_domain
      printf '  当前模式: 外部证书 HTTPS (%s · 端口 %s)\n' "$cur_domain" "$https_port" >&2
    else
      sni=$cur_domain
      printf '  当前模式: ACME 托管 HTTPS (%s · 端口 %s · ACME端口 %s)\n' "$cur_domain" "$https_port" "$acme_port" >&2
    fi

    if [[ -f $script_dir/cert.sh ]]; then
      local status_args=(--root "$root")
      if [[ $cur_mode == external ]] && ! is_ip_host "$cur_domain"; then status_args+=(--external); fi
      bash "$script_dir/cert.sh" status "${status_args[@]}" "$sni" || true
    fi
    if ((DASH_CERT_RENEW_FAILED)); then
      printf '  %s\n' "$(paint '1;31' "最近自动续期失败 ($DASH_CERT_RENEW_TIME · 连续 $DASH_CERT_RENEW_COUNT 次): $DASH_CERT_RENEW_ERR")" >&2
    fi

    printf '\n'
    menu_item 1 '绑定 / 更换域名 (ACME 托管证书)'
    menu_item 2 '绑定 / 切换为外部证书模式（共用 80/443 网站推荐）'
    menu_item 3 '切换为纯 IP 模式（仅本机 HTTP + 自签证书）'
    menu_item 4 '证书操作（续期 / 同步 / 重签 / 刷新外部证书）'
    local auto_active=0 auto_label='启用证书自动续期定时器 (systemd timer)'
    if [[ $root == / ]] && command -v systemctl >/dev/null 2>&1 \
      && systemctl is-active --quiet vps-sub-meter-cert-renew.timer 2>/dev/null; then
      auto_active=1
      auto_label='停用证书自动续期定时器 (systemd timer)'
    fi
    menu_item 5 "$auto_label"
    menu_item 0 '返回主菜单'
    choose 5 '选择域名与证书操作' 0 || return 0
    case $answer in
      1)
        ask '输入已解析到本机的域名（用于启用 HTTPS）' "$cur_domain" || continue
        local new_domain=$answer
        if is_ip_host "$new_domain"; then
          printf '请输入有效域名（不能为纯 IP）。如需 IP 模式请选择 3。\n' >&2
          pause_if_interactive
          continue
        fi
        ask '证书账户邮箱（首次安装 acme.sh 时使用，回车跳过）' '' || continue
        email=$answer
        if ! candidate=$(vsm config prepare --domain="$new_domain" --cert-mode=acme --ports=keep); then
          pause_if_interactive
          continue
        fi
        base_rev=$(jq -r '.base_revision // ""' <<<"$candidate") || return 1
        mode=$(jq -r '.mode' <<<"$candidate") || return 1
        sni=$(jq -r '.tls_sni' <<<"$candidate") || return 1
        acme_port=$(jq -r '.config.server.acme_port' <<<"$candidate") || return 1
        https_port=$(jq -r '.config.server.https_port' <<<"$candidate") || return 1
        printf '订阅模式：%s  订阅域名：%s  HTTPS端口：%s\n' "$mode" "$sni" "$https_port" >&2
        print_port_conflicts "$candidate" || return 1
        confirm '确认保存域名配置、签发/同步 TLS 证书并启用 HTTPS' 1 || continue
        if [[ $root == / ]]; then
          "$script_dir/net.sh" acme-issue "$acme_port" "$sni" "$email" || rc=$?
        fi
        if ((rc == 0)); then
          jq -c '.config' <<<"$candidate" | vsm config apply --if-revision "$base_rev" || rc=$?
        fi
        pause_if_interactive
        ;;
      2)
        ask '输入已解析到本机的域名' "$cur_domain" || continue
        local new_domain=$answer
        if is_ip_host "$new_domain"; then
          printf '请输入有效域名（不能为纯 IP）。\n' >&2
          pause_if_interactive
          continue
        fi
        local suggested_https=$https_port
        [[ $suggested_https == 443 ]] && suggested_https=8443
        ask_port '订阅 HTTPS 监听端口（避开现有网站 443）' "$suggested_https" || continue
        https_port=$answer
        ext_cert=$(jq -r '.server.external_cert_path // ""' <<<"$config") || return 1
        ext_key=$(jq -r '.server.external_key_path // ""' <<<"$config") || return 1
        ask '外部证书 fullchain PEM 路径' "${ext_cert:-/etc/letsencrypt/live/${new_domain}/fullchain.pem}" || continue
        ext_cert=$answer
        ask '外部私钥 privkey PEM 路径' "${ext_key:-/etc/letsencrypt/live/${new_domain}/privkey.pem}" || continue
        ext_key=$answer
        local reality_args=() reality_port
        if jq -e '.nodes.vless_reality_pqc.enabled' <<<"$config" >/dev/null; then
          reality_port=$(jq -r '.nodes.vless_reality_pqc.port' <<<"$config") || return 1
          [[ $reality_port == 443 ]] && reality_port=24443
          ask_port 'REALITY 监听端口（避开现有网站 443）' "$reality_port" node || continue
          reality_args=("--port=vless_reality_pqc=$answer")
        fi
        if ! candidate=$(vsm config prepare --domain="$new_domain" --cert-mode=external --https-port="$https_port" \
          --external-cert="$ext_cert" --external-key="$ext_key" --ports=keep "${reality_args[@]}"); then
          pause_if_interactive
          continue
        fi
        base_rev=$(jq -r '.base_revision // ""' <<<"$candidate") || return 1
        mode=$(jq -r '.mode' <<<"$candidate") || return 1
        sni=$(jq -r '.tls_sni' <<<"$candidate") || return 1
        cert_src=$(jq -r '.plan.cert_source // "external"' <<<"$candidate") || cert_src='external'
        printf '订阅模式：%s  证书来源：%s  URL：https://%s:%s/sub/...\n' "$mode" "$cert_src" "$sni" "$https_port" >&2
        print_port_conflicts "$candidate" || return 1
        confirm '确认校验并导入外部证书、关闭 ACME 监听并应用 HTTPS 配置' 1 || continue
        jq -c '.config' <<<"$candidate" | vsm config apply --if-revision "$base_rev" || rc=$?
        pause_if_interactive
        ;;
      3)
        local cur_ip
        cur_ip=$(jq -r '.public_ip // ""' <<<"$config") || return 1
        ask '节点使用的公网 IP' "${cur_ip:-$VPS_IPV4}" || continue
        local new_ip=$answer
        if [[ -z $new_ip ]]; then
          printf '公网 IP 不能为空。\n' >&2
          pause_if_interactive
          continue
        fi
        if ! candidate=$(vsm config prepare --domain="" --public-ip="$new_ip" --cert-mode=ip --ports=keep); then
          pause_if_interactive
          continue
        fi
        base_rev=$(jq -r '.base_revision // ""' <<<"$candidate") || return 1
        printf '将切换为纯 IP 模式：公网 IP=%s，订阅改为仅本机 HTTP (127.0.0.1:%s)\n' \
          "$new_ip" "$(jq -r '.config.server.http_fallback_port' <<<"$candidate")" >&2
        confirm '确认切换为纯 IP 模式并补齐自签证书' 2 || continue
        if [[ $root == / ]]; then
          bash "$script_dir/cert.sh" self-signed 'www.bing.com' || rc=$?
        fi
        if ((rc == 0)); then
          jq -c '.config' <<<"$candidate" | vsm config apply --if-revision "$base_rev" || rc=$?
        fi
        pause_if_interactive
        ;;
      4)
        if [[ $cur_mode == external ]] && ! is_ip_host "$cur_domain"; then
          ext_cert=$(jq -r '.server.external_cert_path // ""' <<<"$config") || return 1
          ext_key=$(jq -r '.server.external_key_path // ""' <<<"$config") || return 1
          ask '外部证书 fullchain PEM 路径' "${ext_cert:-/etc/letsencrypt/live/${sni}/fullchain.pem}" || continue
          ext_cert=$answer
          ask '外部私钥 privkey PEM 路径' "${ext_key:-/etc/letsencrypt/live/${sni}/privkey.pem}" || continue
          ext_key=$answer
          confirm "确认校验并刷新外部证书 ($sni)" 1 || continue
          vsm config refresh-external "$sni" "$ext_cert" "$ext_key" || rc=$?
          pause_if_interactive
        elif ! is_ip_host "$cur_domain" && [[ $cur_mode != ip ]]; then
          while true; do
            rc=0
            menu_heading "主菜单 › 域名与证书管理 › 证书操作 ($sni)"
            menu_item 1 '续期当前域名证书 (cert.sh renew)'
            menu_item 2 '同步已有 ACME / Let'\''s Encrypt 证书 (cert.sh sync)'
            menu_item 3 '重新申请或复用 Let'\''s Encrypt 证书 (acme-issue)'
            menu_item 0 '返回上一级'
            choose 3 '选择证书操作' 1 || break
            case $answer in
              1)
                confirm "确认检查并续期域名证书 ($sni)" 1 || continue
                if [[ $root == / ]]; then
                  bash "$script_dir/cert.sh" renew "$sni" || rc=$?
                fi
                pause_if_interactive
                ;;
              2)
                confirm "确认同步已有证书 ($sni)" 2 || continue
                if [[ $root == / ]]; then
                  bash "$script_dir/cert.sh" sync "$sni" || rc=$?
                fi
                pause_if_interactive
                ;;
              3)
                ask '证书账户邮箱（首次安装 acme.sh 时使用，回车跳过）' '' || continue
                email=$answer
                confirm "确认申请或复用 Let's Encrypt 证书 ($sni)" 2 || continue
                if [[ $root == / ]]; then
                  "$script_dir/net.sh" acme-issue "$acme_port" "$sni" "$email" || rc=$?
                fi
                pause_if_interactive
                ;;
            esac
          done
        else
          confirm '确认检查并补齐 IP 模式自签证书并重载' 2 || continue
          if [[ $root == / ]]; then
            bash "$script_dir/cert.sh" self-signed "$sni" || rc=$?
            if ((rc == 0)); then vsm apply || rc=$?; fi
            if ((rc == 0)); then bash "$script_dir/cert.sh" reload "$sni" || rc=$?; fi
            pause_if_interactive
          fi
        fi
        ;;
      5)
        if [[ $root != / ]]; then
          printf '沙箱模式下不支持修改宿主机 systemd 定时器。\n' >&2
          pause_if_interactive
          continue
        fi
        if [[ $cur_mode == external ]] || is_ip_host "$cur_domain" || [[ $cur_mode == ip ]]; then
          printf '仅 ACME 托管域名模式需要自动续期定时器。\n' >&2
          pause_if_interactive
          continue
        fi
        if ((auto_active)); then
          confirm '确认停用证书自动续期定时器' 2 || continue
          bash "$script_dir/cert.sh" auto-disable || rc=$?
        else
          confirm '确认启用证书自动续期定时器' 1 || continue
          bash "$script_dir/cert.sh" auto-enable || rc=$?
        fi
        pause_if_interactive
        ;;
    esac
  done
}

# ── 6. Argo 隧道与优选 IP ──

argo_ips_preview() {
  local cfg=$1 file_raw file_path
  if [[ -f $script_dir/argo.sh ]]; then
    local out
    out=$(VSM_ROOT="$root" bash "$script_dir/argo.sh" ips-show 2>/dev/null || true)
    if [[ -n $out ]]; then
      awk '
        { lines[NR] = $0 }
        END {
          limit = (NR > 6 ? 5 : NR)
          for (i = 1; i <= limit; i++) {
            printf "%s%s", (i > 1 ? "、" : ""), lines[i]
          }
          if (NR > 6) printf " 等共 %d 个", NR
        }
      ' <<<"$out"
    else
      printf '（暂无，仅使用隧道域名）'
    fi
    return 0
  fi
  file_raw=$(jq -r '.argo.preferred_ips_file // "/etc/vps-sub-meter/argo-ips.txt"' <<<"$cfg")
  file_path=$( [[ $root == / ]] && printf '%s' "$file_raw" || printf '%s/%s' "$prefix" "${file_raw#/}" )
  if [[ -s $file_path ]]; then
    grep -vE '^[[:space:]]*(#|$)' "$file_path" | awk '
      { lines[NR] = $0 }
      END {
        limit = (NR > 6 ? 5 : NR)
        for (i = 1; i <= limit; i++) {
          printf "%s%s", (i > 1 ? "、" : ""), lines[i]
        }
        if (NR > 6) printf " 等共 %d 个", NR
      }
    ' || printf '（暂无，仅使用隧道域名）'
  else
    printf '（暂无，仅使用隧道域名）'
  fi
}

argo_ips_candidate() {
  local raw_input=$1 mode=${2:-set}
  if [[ -f $script_dir/argo.sh ]]; then
    if [[ $mode == clear || $raw_input == '清空' ]]; then
      VSM_ROOT="$root" bash "$script_dir/argo.sh" ips-clear --stdout
    elif [[ $mode == append ]]; then
      VSM_ROOT="$root" bash "$script_dir/argo.sh" ips-set --append --stdout <<<"$raw_input"
    else
      VSM_ROOT="$root" bash "$script_dir/argo.sh" ips-set --stdout <<<"$raw_input"
    fi
    return $?
  fi
  local tok ip_part cc_part
  if [[ $mode == clear || $raw_input == '清空' ]]; then
    printf '# Argo 优选 IP 列表\n'
    return
  fi
  local norm=${raw_input//,/ }
  norm=${norm//，/ }
  local -a toks=() entries=()
  read -r -a toks <<<"$norm"
  for tok in "${toks[@]}"; do
    [[ -n $tok ]] || continue
    ip_part=${tok%%#*}
    cc_part=${tok#*#}
    [[ $tok == *#* ]] || cc_part=''
    if [[ ! $ip_part =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]]; then
      printf 'Argo 优选 IP 必须是公网 IPv4 地址: %s\n' "$tok" >&2
      return 2
    fi
    if [[ $ip_part =~ ^(10\.|127\.|169\.254\.|192\.168\.|172\.(1[6-9]|2[0-9]|3[01])\.|100\.(6[4-9]|[7-9][0-9]|1[01][0-9]|12[0-7])\.) ]]; then
      printf 'Argo 优选 IP 必须是公网 IPv4 地址: %s\n' "$tok" >&2
      return 2
    fi
    if [[ $cc_part =~ ^[A-Za-z]{2}$ ]]; then
      entries+=("${ip_part}#${cc_part^^}")
    else
      entries+=("$ip_part")
    fi
  done
  [[ ${#entries[@]} -gt 0 ]] || { printf '请输入至少一个 Argo 优选 IP\n' >&2; return 2; }
  printf '# Argo 优选 IP 列表\n'
  printf '%s\n' "${entries[@]}"
}

manage_argo_ips_submenu() {
  local snapshot current base_rev ips_file_raw preview ips_contents updated rc
  while true; do
    rc=0
    menu_heading '主菜单 › Argo 隧道与优选 IP › 优选 IP 管理'
    snapshot=$(vsm config show --with-revision) || { pause_if_interactive; return 1; }
    current=$(jq -c '.config' <<<"$snapshot") || return 1
    base_rev=$(jq -r '.base_revision' <<<"$snapshot") || return 1
    ips_file_raw=$(jq -r '.argo.preferred_ips_file // "/etc/vps-sub-meter/argo-ips.txt"' <<<"$current") || return 1
    preview=$(argo_ips_preview "$current")
    printf '  优选 IP 文件: %s\n' "$ips_file_raw" >&2
    printf '  当前优选 IP : %s\n\n' "$preview" >&2
    menu_item 1 '查看全部优选 IP 列表'
    menu_item 2 '覆盖设置优选 IP（自动 GeoIP 识国）'
    menu_item 3 '追加优选 IP（保留现有并去重）'
    menu_item 4 '清空优选 IP（仅使用隧道域名）'
    menu_item 0 '返回上一级'
    choose 4 '选择优选 IP 操作' 0 || return 0
    case $answer in
      1)
        if [[ -f $script_dir/argo.sh ]]; then
          local full_list
          full_list=$(VSM_ROOT="$root" bash "$script_dir/argo.sh" ips-show 2>/dev/null || true)
          if [[ -n $full_list ]]; then
            run_less_or_print "$full_list"
          else
            printf '当前没有配置优选 IP（仅使用隧道域名）。\n'
            pause_if_interactive
          fi
        else
          printf '当前优选 IP：%s\n' "$preview"
          pause_if_interactive
        fi
        ;;
      2)
        printf '%s\n' '可输入多个公网 IPv4（支持 IP#HK 格式或自动查 GeoIP 补全国家），用逗号或空格分隔。' >&2
        ask '输入新的优选 IP 列表（0 返回）' || continue
        [[ -n $answer ]] || continue
        ips_contents=$(argo_ips_candidate "$answer" set) || { pause_if_interactive; continue; }
        updated=$(jq -c 'del(.argo.preferred_ips)' <<<"$current") || return 1
        confirm '确认覆盖优选 IP 列表并应用订阅' 1 || continue
        vsm config apply --if-revision "$base_rev" --argo-ips-from /dev/fd/4 4<<<"$ips_contents" <<<"$updated" || rc=$?
        pause_if_interactive
        ;;
      3)
        printf '%s\n' '输入要追加的公网 IPv4（用逗号或空格分隔，自动去重并补全国家）。' >&2
        ask '输入要追加的优选 IP（0 返回）' || continue
        [[ -n $answer ]] || continue
        ips_contents=$(argo_ips_candidate "$answer" append) || { pause_if_interactive; continue; }
        updated=$(jq -c 'del(.argo.preferred_ips)' <<<"$current") || return 1
        confirm '确认追加优选 IP 并应用订阅' 1 || continue
        vsm config apply --if-revision "$base_rev" --argo-ips-from /dev/fd/4 4<<<"$ips_contents" <<<"$updated" || rc=$?
        pause_if_interactive
        ;;
      4)
        ips_contents=$(argo_ips_candidate '清空' clear) || { pause_if_interactive; continue; }
        updated=$(jq -c 'del(.argo.preferred_ips)' <<<"$current") || return 1
        confirm '确认清空优选 IP（仅使用隧道域名）并应用订阅' 2 || continue
        vsm config apply --if-revision "$base_rev" --argo-ips-from /dev/fd/4 4<<<"$ips_contents" <<<"$updated" || rc=$?
        pause_if_interactive
        ;;
    esac
  done
}

menu_argo() {
  require_initialized || return 1
  local current enabled td_cur sd_cur default_sd token reuse_token has_saved_token td sd updated rc ips_file_raw ip_action preview
  local snapshot base_rev ips_contents
  local token_file=$prefix/etc/cloudflared/vps-sub-meter-argo.token
  while true; do
    token=''
    reuse_token=0
    has_saved_token=0
    rc=0
    finish_version_check || true
    menu_heading '主菜单 › Argo 隧道与优选 IP'
    snapshot=$(vsm config show --with-revision) || { pause_if_interactive '按回车返回主菜单'; return 1; }
    current=$(jq -c '.config' <<<"$snapshot") || return 1
    base_rev=$(jq -r '.base_revision' <<<"$snapshot") || return 1
    enabled=$(jq -r '.argo.enabled' <<<"$current") || return 1
    td_cur=$(jq -r '.argo.tunnel_domain' <<<"$current") || return 1
    sd_cur=$(jq -r '.argo.sub_domain' <<<"$current") || return 1
    ips_file_raw=$(jq -r '.argo.preferred_ips_file // "/etc/vps-sub-meter/argo-ips.txt"' <<<"$current") || return 1
    if [[ -s $token_file ]] && [[ -n $(tr -d '[:space:]' <"$token_file") ]]; then has_saved_token=1; fi
    printf '  当前 Argo 状态: %s' "$([[ $enabled == true ]] && paint 32 '已启用' || paint 2 '未启用')" >&2
    if [[ -n $td_cur ]]; then
      printf ' (tunnel=%s, sub=%s)' "$td_cur" "${sd_cur:-$td_cur}" >&2
    fi
    if ((has_saved_token)); then
      printf ' [已保存 Token]' >&2
    fi
    printf '\n' >&2
    local cf_line="  cloudflared   : ${CF_VERSION_LABEL}"
    if [[ -n $LATEST_CF_VER ]]; then
      cf_line+="  |  GitHub 最新: ${LATEST_CF_VER}"
      if ((HAS_CF_UPDATE)); then
        cf_line+=" $(paint '1;33' '(可更新)')"
      fi
    fi
    printf '%s\n' "$cf_line" >&2
    preview=$(argo_ips_preview "$current")
    printf '  优选 IP 文件  : %s\n' "$ips_file_raw" >&2
    printf '  当前优选 IP   : %s\n' "$preview" >&2

    printf '\n'
    menu_item 1 '配置并启用 Argo 隧道'
    menu_item 2 '停用 Argo 隧道'
    menu_item 3 '优选 IP 管理（查看 / 覆盖 / 追加 / 清空）'
    menu_item 4 '检查本机与公网订阅连通性'
    menu_item 5 '重新生成 Cloudflared 回源规则'
    menu_item 6 '更新 cloudflared'
    menu_item 0 '返回主菜单'
    choose 6 '选择 Argo 操作' 0 || return 0
    case $answer in
      1)
        if ((has_saved_token)); then
          ask_tunnel_token 'Cloudflare Tunnel Token（回车沿用已保存 Token，0 返回）' || continue
        else
          ask_tunnel_token || continue
        fi
        token=$answer
        if [[ -z $token ]]; then
          if ((has_saved_token)); then
            reuse_token=1
          else
            printf 'Tunnel Token 不能为空。\n' >&2
            pause_if_interactive
            continue
          fi
        fi
        ask 'Argo 节点接入域名 (WebSocket)' "$td_cur" || continue
        td=$answer
        if [[ -z $td ]]; then
          printf 'tunnel_domain 不能为空。\n' >&2
          pause_if_interactive
          continue
        fi
        default_sd=$sd_cur
        if [[ -z $default_sd || $default_sd == "$td_cur" ]]; then default_sd=$td; fi
        ask 'Argo 订阅域名 (可与节点域名相同，需指向本隧道)' "$default_sd" || continue
        sd=${answer:-$td}
        updated=$(jq -c --arg td "$td" --arg sd "$sd" \
          '.argo.enabled = true | .argo.tunnel_domain = $td | .argo.sub_domain = $sd | del(.argo.preferred_ips)' <<<"$current") || return 1
        printf '%s\n' '可输入多个公网 IPv4（支持 IP#HK 格式或自动查 GeoIP 补全国家），用逗号或空格分隔。' \
          '直接回车保留当前文件，输入「清空」仅使用隧道域名。' >&2
        ask 'Argo 优选 IP（0 返回）' || continue
        ip_action=$answer
        if [[ -n $ip_action ]]; then
          ips_contents=$(argo_ips_candidate "$ip_action" set) || { pause_if_interactive; continue; }
          updated=$(jq -c 'del(.argo.preferred_ips)' <<<"$updated") || return 1
        fi
        confirm '确认写入 Argo 配置并生效' 1 || continue
        local -a apply_args=(config apply --if-revision "$base_rev")
        if [[ -n $token && $root == / ]]; then apply_args+=(--argo-token-from /dev/fd/3); fi
        if [[ -n $ip_action ]]; then
          vsm "${apply_args[@]}" --argo-ips-from /dev/fd/4 3<<<"$token" 4<<<"$ips_contents" <<<"$updated" || rc=$?
        else
          vsm "${apply_args[@]}" 3<<<"$token" <<<"$updated" || rc=$?
        fi
        pause_if_interactive
        ;;
      2)
        confirm '确认停用 Argo 隧道并重新应用配置' 2 || continue
        updated=$(jq -c '.argo.enabled = false' <<<"$current") || return 1
        vsm config apply --if-revision "$base_rev" <<<"$updated" || rc=$?
        pause_if_interactive
        ;;
      3)
        manage_argo_ips_submenu || true
        ;;
      4)
        if [[ $enabled != true ]]; then
          printf 'Argo 隧道尚未启用。\n' >&2
          pause_if_interactive
          continue
        fi
        if [[ $root == / ]]; then
          bash "$script_dir/argo.sh" check || true
          pause_if_interactive
        fi
        ;;
      5)
        if [[ $enabled != true ]]; then
          printf 'Argo 隧道尚未启用。\n' >&2
          pause_if_interactive
          continue
        fi
        confirm '确认重新生成 Cloudflared 回源规则' 2 || continue
        if [[ $root == / ]]; then
          bash "$script_dir/argo.sh" refresh --require-token || rc=$?
          pause_if_interactive
        fi
        ;;
      6) update_cloudflared_menu ;;
    esac
  done
}

# ── 7. 部署、配置与诊断 ──

initialize() {
  local current host domain ip interface quota reset_day node candidate email='' mode sni
  local direct_nodes=()
  load_direct_nodes --defaults || return 1
  local acme_port https_port cert_args=() ext_cert='' ext_key=''
  local detected default_ip replace=() show=() port_args=() proto_args=() keep_label='使用模板默认端口' port_choice=1
  menu_heading '主菜单 › 部署、配置与诊断 › 初始化 / 重新配置向导'
  printf '  回车采用方括号中的默认值，输入 0 返回。\n\n'
  if [[ -e $config_path || -L $config_path ]]; then
    replace=(--replace)
    keep_label='沿用当前端口'
  else
    show=(--defaults)
    menu_section '选择协议与内核方案'
    menu_item 1 '完整五节点双核 (Xray + sing-box · 常驻 3 进程)'
    menu_item 2 'Xray 单核 (REALITY + XHTTP PQC · 常驻 2 进程)'
    menu_item 3 'sing-box 单核 (AnyTLS + Hy2 + TUIC · 常驻 2 进程)'
    menu_item 4 '自定义启用节点'
    menu_item 0 '返回'
    choose 4 '选择协议方案' 1 || return 0
    case $answer in
      1) proto_args=(--preset=full) ;;
      2) proto_args=(--preset=xray-only) ;;
      3) proto_args=(--preset=singbox-only) ;;
      4)
        for node in "${direct_nodes[@]}"; do
          choose 2 "启用节点 $node（1 是 / 2 否 / 0 返回）" 1 || return 0
          if [[ $answer == 1 ]]; then
            proto_args+=("--enable-node=$node")
          else
            proto_args+=("--disable-node=$node")
          fi
        done
        ;;
    esac
  fi
  current=$(vsm config show "${show[@]}") || return 1
  default_ip=$(jq -r '.public_ip' <<<"$current") || return 1
  interface=$(jq -r '.interface' <<<"$current") || return 1
  if [[ $root == / ]]; then
    if [[ -z $default_ip ]]; then
      default_ip=$(curl --disable --noproxy '*' --fail --silent --connect-timeout 3 --max-time 5 https://api.ipify.org) ||
        default_ip=$(curl --disable --noproxy '*' --fail --silent --connect-timeout 3 --max-time 5 https://api64.ipify.org) || default_ip=''
    fi
    if [[ ${#show[@]} -gt 0 ]]; then
      detected=$(ip -4 route show default 2>/dev/null | awk '$1 == "default" {for (i = 2; i < NF; i++) if ($i == "dev" && $(i + 1) != "lo") {print $(i + 1); exit}}') || detected=''
      if [[ -z $detected ]]; then
        detected=$(ip -6 route show default 2>/dev/null | awk '$1 == "default" {for (i = 2; i < NF; i++) if ($i == "dev" && $(i + 1) != "lo") {print $(i + 1); exit}}') || detected=''
      fi
      interface=${detected:-$interface}
    fi
  fi
  host=$(jq -r '.domain' <<<"$current") || return 1
  ask '订阅域名（推荐，启用 HTTPS；填公网 IP 则退回明文 HTTP）' "${host:-$default_ip}" || return 0
  host=$answer
  if [[ -z $host ]]; then
    printf '请输入域名或公网 IP。\n' >&2
    pause_if_interactive
    return 1
  elif is_ip_host "$host"; then
    domain=''
    ip=$host
    cert_args=(--cert-mode=ip)
  else
    domain=$host
    ask '节点使用的公网 IP' "$default_ip" || return 0
    ip=$answer
    menu_section '证书与 HTTPS 模式'
    menu_item 1 '项目托管 ACME（默认，使用 ACME 端口 80 申请并自动续期）'
    menu_item 2 '外部证书（共用 80/443 网站推荐：不占用 80/443，自选 HTTPS 端口与证书路径）'
    menu_item 0 '返回'
    choose 2 '选择域名证书模式' 1 || return 0
    case $answer in
      1)
        cert_args=(--cert-mode=acme)
        ;;
      2)
        local cur_https_port
        cur_https_port=$(jq -r '.server.https_port // 443' <<<"$current") || return 1
        [[ $cur_https_port == 443 ]] && cur_https_port=8443
        ask_port '订阅 HTTPS 监听端口（避开现有网站占用的 443）' "$cur_https_port" || return 0
        https_port=$answer
        ext_cert=$(jq -r '.server.external_cert_path // ""' <<<"$current") || return 1
        ext_key=$(jq -r '.server.external_key_path // ""' <<<"$current") || return 1
        ask '外部证书 fullchain PEM 路径' "${ext_cert:-/etc/letsencrypt/live/${domain}/fullchain.pem}" || return 0
        ext_cert=$answer
        ask '外部私钥 privkey PEM 路径' "${ext_key:-/etc/letsencrypt/live/${domain}/privkey.pem}" || return 0
        ext_key=$answer
        cert_args=(--cert-mode=external "--https-port=$https_port" "--external-cert=$ext_cert" "--external-key=$ext_key")
        if ((${#show[@]} > 0)); then port_choice=2; fi
        ;;
    esac
  fi
  quota=$(jq -r '.traffic.monthly_gb' <<<"$current") || return 1
  ask '每月流量 GiB（不限可输入 0.0，0 返回）' "$quota" || return 0
  quota=$answer
  reset_day=$(jq -r '.traffic.reset_day' <<<"$current") || return 1
  ask '每月重置日 (1-31)' "$reset_day" || return 0
  reset_day=$answer
  menu_section '节点端口方案'
  menu_item 1 "$keep_label"
  menu_item 2 '随机分配端口'
  menu_item 3 '逐个设置端口'
  menu_item 0 '返回'
  choose 3 '选择端口方案' "$port_choice" || return 0
  case $answer in
    1) port_args=(--ports=keep) ;;
    2) port_args=(--ports=random) ;;
    3)
      port_args=(--ports=keep)
      for node in "${direct_nodes[@]}"; do ask_node_port "$current" "$node" port_args || return 0; done
      ;;
  esac
  if ! candidate=$(vsm config prepare --domain="$domain" --public-ip="$ip" --interface="$interface" \
    --monthly-gib="$quota" --reset-day="$reset_day" "${cert_args[@]}" "${proto_args[@]}" "${port_args[@]}"); then
    pause_if_interactive
    return 1
  fi
  local base_rev='' needed_cores='xray,sing-box' cert_src=''
  base_rev=$(jq -r '.base_revision // ""' <<<"$candidate") || return 1
  needed_cores=$(jq -r 'if .plan then ([.plan.required_cores[] | select(.enabled and (.name == "xray" or .name == "sing-box")) | .name] | join(",")) else "xray,sing-box" end' <<<"$candidate") || needed_cores='xray,sing-box'
  [[ -n $needed_cores ]] || needed_cores='none'
  mode=$(jq -r '.mode' <<<"$candidate") || return 1
  cert_src=$(jq -r '.plan.cert_source // ""' <<<"$candidate") || cert_src=''
  sni=$(jq -r '.tls_sni' <<<"$candidate") || return 1
  if [[ $mode != ip && $cert_src == managed-acme ]]; then
    ask '证书账户邮箱（首次安装 acme.sh 时使用，回车跳过）' '' || return 0
    email=$answer
  fi
  menu_section '部署预览'
  jq -r '"部署模式：\(.mode)  证书来源：\(.plan.cert_source // "-")  HTTPS端口：\(.config.server.https_port)  网卡：\(.config.interface)  月额度：\(.config.traffic.monthly_gb) GiB  重置日：\(.config.traffic.reset_day)",
    (.config.nodes[] | select(.enabled) | "  \(.name): \(.port)"),
    (if .plan then "  需要内核：\([.plan.required_cores[] | select(.enabled) | .name] | join(", "))  预期常驻进程：\(.plan.expected_resident_processes | length) 个 (\(.plan.expected_resident_processes | join(", ")))" else empty end)' <<<"$candidate" || return 1
  print_port_conflicts "$candidate" || return 1
  if [[ $mode == ip ]]; then
    printf '订阅 HTTP 仅监听本机。可使用 SSH 转发、Argo 或域名 HTTPS 在远程设备上导入。\n' >&2
  else
    https_port=$(jq -r '.config.server.https_port' <<<"$candidate") || return 1
    if [[ $https_port == 443 ]]; then
      printf '订阅协议：HTTPS (https://%s/sub/...)\n' "$sni"
    else
      printf '订阅协议：HTTPS (https://%s:%s/sub/...)\n' "$sni" "$https_port"
    fi
  fi
  confirm '确认保存配置并部署' 1 || return 0

  local rc=0
  if [[ $root == / ]]; then
    "$script_dir/cores.sh" ensure --cores "$needed_cores" || rc=$?
    if ((rc == 0)); then
      if [[ $mode == ip ]]; then
        "$script_dir/cert.sh" self-signed "$sni" || rc=$?
      elif [[ $cert_src == managed-acme ]]; then
        acme_port=$(jq -r '.config.server.acme_port' <<<"$candidate") || rc=$?
        if ((rc == 0)); then
          "$script_dir/net.sh" acme-issue "$acme_port" "$sni" "$email" || rc=$?
        fi
      fi
    fi
  fi
  if ((rc == 0)); then
    jq -c '.config' <<<"$candidate" | vsm config apply --if-revision "$base_rev" || rc=$?
  fi
  pause_if_interactive '按回车返回'
  return "$rc"
}

apply_config() {
  require_initialized || return 1
  local rc=0
  vsm apply || rc=$?
  pause_if_interactive '按回车返回'
  return "$rc"
}

show_system_details() {
  require_initialized || return 1
  collect_vps_info
  menu_heading '主菜单 › 部署、配置与诊断 › 系统与运行详情'
  vsm status || true
  menu_section 'VPS 硬件与网络栈'
  print_kv_pair '操作系统' "$VPS_OS" '内核版本' "$VPS_KERNEL"
  print_kv_pair '处理器' "$VPS_CPU" '虚拟化' "$VPS_VIRT"
  print_kv_pair '拥塞控制' "$VPS_BBR" '公网 IPv4' "$VPS_IPV4"
  print_kv_pair '公网 IPv6' "$VPS_IPV6"
  menu_section '关键文件路径'
  print_kv_pair '主配置' '/etc/vps-sub-meter/config.toml' '密钥库' '/etc/vps-sub-meter/secrets.json'
  print_kv_pair '优选 IP' "$DASH_ARGO_IPS_FILE" '模板目录' '/etc/vps-sub-meter/templates/'
  print_kv_pair '内核配置' '/etc/vps-sub-meter/{xray,sing-box}/config.json' '运行时目录' '/var/lib/vps-sub-meter/'
  pause_if_interactive
}

menu_deploy_diag() {
  local rc=0
  while true; do
    rc=0
    menu_heading '主菜单 › 部署、配置与诊断'
    local apply_label='应用当前配置（校验并热发布）'
    if [[ -e $config_path && $ST_PENDING == true ]]; then
      apply_label+=" $(paint '1;33' '★ 待应用')"
    fi
    menu_item 1 "$apply_label"
    menu_item 2 '初始化 / 重新配置向导'
    menu_item 3 '查看部署计划与端口监听总览 (vsm plan)'
    menu_item 4 '查看系统与运行详情 (vsm status + VPS 硬件与路径)'
    menu_item 5 '查看当前脱敏配置 (vsm config show)'
    menu_item 6 '恢复中断的部署 (vsm recover)'
    menu_item 0 '返回主菜单'
    choose 6 '选择操作' 0 || return 0
    case $answer in
      1) apply_config || true; DASH_STATUS_JSON=$(vsm status --json 2>/dev/null || true); ST_PENDING=$(jq -r '.pending_changes // false' <<<"$DASH_STATUS_JSON" 2>/dev/null || printf 'false') ;;
      2) initialize || true; collect_dashboard_data ;;
      3)
        require_initialized || continue
        menu_heading '主菜单 › 部署、配置与诊断 › 部署计划总览'
        vsm plan || true
        pause_if_interactive
        ;;
      4) show_system_details || true ;;
      5)
        require_initialized || continue
        local cfg_pretty
        cfg_pretty=$(vsm config show | jq . 2>/dev/null || vsm config show) || { pause_if_interactive; continue; }
        menu_heading '主菜单 › 部署、配置与诊断 › 当前配置 (JSON)'
        run_less_or_print "$cfg_pretty"
        ;;
      6)
        confirm '确认恢复上次中断前保存的部署快照' 2 || continue
        vsm recover || rc=$?
        pause_if_interactive
        ;;
    esac
  done
}

# ── 8. 服务、日志与安全调优 ──

view_logs() {
  local unit='' label='' mode=1
  if [[ $root != / ]]; then
    menu_heading '主菜单 › 服务、日志与安全调优 › 运行日志'
    printf '沙箱模式下无法读取宿主机 systemd 日志。\n' >&2
    pause_if_interactive
    return 0
  fi
  if ! command -v journalctl >/dev/null 2>&1; then
    menu_heading '主菜单 › 服务、日志与安全调优 › 运行日志'
    printf '当前系统未检测到 journalctl，无法查看服务日志。\n' >&2
    pause_if_interactive
    return 1
  fi

  while true; do
    menu_heading '主菜单 › 服务、日志与安全调优 › 运行日志'
    menu_item 1 '订阅服务 (vps-sub-meter)'
    menu_item 2 'Xray 内核 (vps-sub-meter-xray)'
    menu_item 3 'sing-box 内核 (vps-sub-meter-singbox)'
    menu_item 4 'Argo 隧道 (vps-sub-meter-argo)'
    menu_item 5 '证书自动续期 (vps-sub-meter-cert-renew)'
    menu_item 6 '全部核心服务综合日志'
    menu_item 0 '返回上一级'
    choose 6 '选择要查看日志的服务' 0 || return 0
    case $answer in
      1) unit='vps-sub-meter.service'; label='订阅服务' ;;
      2) unit='vps-sub-meter-xray.service'; label='Xray 内核' ;;
      3) unit='vps-sub-meter-singbox.service'; label='sing-box 内核' ;;
      4) unit='vps-sub-meter-argo.service'; label='Argo 隧道' ;;
      5) unit='vps-sub-meter-cert-renew.service'; label='证书自动续期' ;;
      6) unit='ALL'; label='全部核心服务' ;;
    esac

    while true; do
      menu_heading "日志操作 · ${label}"
      menu_item 1 '查看最近 50 行'
      menu_item 2 '查看最近 200 行'
      menu_item 3 '实时跟踪日志 (Ctrl+C 停止返回)'
      menu_item 4 '仅查看警告与错误 (最近 100 条)'
      menu_item 0 '返回上一级'
      choose 4 '选择查看方式' 1 || break
      mode=$answer

      local -a units=()
      if [[ $unit == ALL ]]; then
        units=(-u vps-sub-meter.service -u vps-sub-meter-xray.service -u vps-sub-meter-singbox.service -u vps-sub-meter-argo.service -u vps-sub-meter-cert-renew.service)
      else
        units=(-u "$unit")
      fi

      clear_screen
      case $mode in
        1)
          journalctl "${units[@]}" -n 50 --no-pager || true
          pause_if_interactive
          ;;
        2)
          if "$interactive" && command -v less >/dev/null 2>&1; then
            journalctl "${units[@]}" -n 200 --no-pager | less -R +G || true
          else
            journalctl "${units[@]}" -n 200 --no-pager || true
            pause_if_interactive
          fi
          ;;
        3)
          printf '正在实时跟踪 %s 日志，按 Ctrl+C 停止并返回...\n\n' "$label" >&2
          trap ':' INT
          journalctl "${units[@]}" -n 30 -f || true
          if "$interactive"; then
            trap 'cleanup; exit 130' INT
          else
            trap - INT
          fi
          printf '\n' >&2
          pause_if_interactive
          ;;
        4)
          journalctl "${units[@]}" -p warning -n 100 --no-pager || true
          pause_if_interactive
          ;;
      esac
    done
  done
}

manage_services_submenu() {
  if [[ $root != / ]] || ! command -v systemctl >/dev/null 2>&1; then
    menu_heading '主菜单 › 服务、日志与安全调优 › 服务状态与快捷重启'
    printf '当前环境不支持管理宿主机 systemd 服务。\n' >&2
    pause_if_interactive
    return 0
  fi
  local -a units=(
    'vps-sub-meter.service'
    'vps-sub-meter-xray.service'
    'vps-sub-meter-singbox.service'
    'vps-sub-meter-argo.service'
    'vps-sub-meter-cert-renew.timer'
  )
  local -a labels=(
    '订阅控制面 (vps-sub-meter)'
    'Xray 内核 (vps-sub-meter-xray)'
    'sing-box 内核 (vps-sub-meter-singbox)'
    'Argo 隧道 (vps-sub-meter-argo)'
    '证书续期定时器 (vps-sub-meter-cert-renew.timer)'
  )
  while true; do
    menu_heading '主菜单 › 服务、日志与安全调优 › 服务状态与快捷重启'
    local i st en since
    for ((i = 0; i < ${#units[@]}; i++)); do
      st=$(systemctl is-active "${units[i]}" 2>/dev/null || printf 'inactive')
      en=$(systemctl is-enabled "${units[i]}" 2>/dev/null || printf 'disabled')
      since=$(systemctl show -p ActiveEnterTimestamp --value "${units[i]}" 2>/dev/null || true)
      printf '  %d. %-42s [%s / %s]%s\n' \
        "$((i + 1))" "${labels[i]}" "$(format_svc_state_label "$st")" "$en" "${since:+ · 启动于 $since}"
    done
    printf '\n'
    menu_item 1 '重启订阅控制面 (vps-sub-meter)'
    menu_item 2 '重启 Xray 内核'
    menu_item 3 '重启 sing-box 内核'
    menu_item 4 '重启 Argo 隧道'
    menu_item 5 '一键重启全部活跃核心服务'
    menu_item 0 '返回上一级'
    choose 5 '选择操作' 0 || return 0
    case $answer in
      1|2|3|4)
        local target_unit=${units[answer - 1]}
        confirm "确认重启 ${target_unit}" 2 || continue
        systemctl restart "$target_unit" || true
        systemctl status "$target_unit" --no-pager -n 5 || true
        pause_if_interactive
        ;;
      5)
        confirm '确认重启全部已启用的核心服务 (vsm / xray / sing-box / argo)' 2 || continue
        for i in 0 1 2 3; do
          if systemctl is-enabled --quiet "${units[i]}" 2>/dev/null || systemctl is-active --quiet "${units[i]}" 2>/dev/null; then
            printf '正在重启 %s ...\n' "${units[i]}"
            systemctl restart "${units[i]}" || true
          fi
        done
        pause_if_interactive
        ;;
    esac
  done
}

manage_network_tune() {
  local rc=0
  if [[ ! -f $script_dir/net.sh ]]; then
    printf '找不到网络调优脚本: %s\n' "$script_dir/net.sh" >&2
    pause_if_interactive
    return 1
  fi
  while true; do
    rc=0
    menu_heading '主菜单 › 服务、日志与安全调优 › 内核网络参数调优'
    VSM_ROOT="$root" bash "$script_dir/net.sh" tune-preview || true
    printf '\n'
    if [[ $root != / ]]; then
      printf '沙箱模式下仅展示预览，不修改宿主机 sysctl。\n' >&2
      pause_if_interactive
      return 0
    fi
    menu_item 1 '应用全部推荐参数（记录原值）'
    menu_item 2 '仅应用指定键（逗号分隔，如 net.ipv4.tcp_congestion_control,net.core.default_qdisc）'
    menu_item 3 '恢复项目记录的原值（跳过管理员后续改动过的键）'
    menu_item 0 '返回上一级'
    choose 3 '选择操作' 0 || return 0
    case $answer in
      1)
        confirm '确认写入 /etc/sysctl.d/99-vps-sub-meter.conf 并应用推荐参数' 2 || continue
        VSM_ROOT="$root" bash "$script_dir/net.sh" tune-sysctl || rc=$?
        ;;
      2)
        ask '请输入要应用的 sysctl 键（逗号分隔）' '' || continue
        [[ -n $answer ]] || continue
        confirm "确认应用选中的参数 ($answer)" 2 || continue
        VSM_ROOT="$root" bash "$script_dir/net.sh" tune-sysctl --keys "$answer" || rc=$?
        ;;
      3)
        confirm '确认恢复项目有记录且未被手动改动的参数' 2 || continue
        VSM_ROOT="$root" bash "$script_dir/net.sh" restore-sysctl || rc=$?
        ;;
    esac
    pause_if_interactive
  done
}

sync_ufw_submenu() {
  require_initialized || return 1
  if [[ ! -f $script_dir/net.sh ]]; then
    printf '找不到网络脚本: %s\n' "$script_dir/net.sh" >&2
    pause_if_interactive
    return 1
  fi
  local plan_json
  plan_json=$(vsm plan --json) || { pause_if_interactive; return 1; }
  local -a specs=()
  mapfile -t specs < <(jq -r '
    [.listeners[]
      | select(.bind == "0.0.0.0" and .port > 0 and (.purpose | startswith("argo-") | not))
      | "\(.port)\(if .end_port then ":\(.end_port)" else "" end)/\(.transport | ascii_downcase)"
    ] | unique[]
  ' <<<"$plan_json")
  menu_heading '主菜单 › 服务、日志与安全调优 › 同步 UFW 防火墙规则'
  printf '  根据当前配置计算得到以下放行端口：\n'
  if [[ ${#specs[@]} -eq 0 ]]; then
    printf '  （无对外监听端口）\n'
  else
    printf '    %s\n' "${specs[@]}"
  fi
  printf '\n'
  if [[ $root != / ]]; then
    printf '沙箱模式下不修改宿主机防火墙。\n' >&2
    pause_if_interactive
    return 0
  fi
  confirm '确认同步上述规则到 UFW（若未安装/未启用 UFW 将自动跳过）' 2 || return 0
  VSM_ROOT="$root" bash "$script_dir/net.sh" sync-ufw "${specs[@]}" || true
  pause_if_interactive
}

rotate_keys() {
  require_initialized || return 1
  confirm '确认轮换全部节点密钥，客户端需刷新订阅' 2 || return 0
  local rc=0
  vsm keys rotate --yes || rc=$?
  pause_if_interactive '按回车返回'
  return "$rc"
}

menu_ops_security() {
  while true; do
    menu_heading '主菜单 › 服务、日志与安全调优'
    menu_item 1 '查看运行日志 (journalctl)'
    menu_item 2 '服务状态与快捷重启 (systemd)'
    menu_item 3 '内核网络参数调优 (BBR / UDP / MPTCP)'
    menu_item 4 '同步 UFW 防火墙规则'
    menu_item 5 '轮换全部代理节点密钥'
    menu_item 0 '返回主菜单'
    choose 5 '选择运维操作' 0 || return 0
    case $answer in
      1) view_logs || true ;;
      2) manage_services_submenu || true ;;
      3) manage_network_tune || true ;;
      4) sync_ufw_submenu || true ;;
      5) rotate_keys || true ;;
    esac
  done
}

# ── 9. 更新、模板与卸载 ──

upgrade_vsm_submenu() {
  local rc=0
  if [[ ! -f $script_dir/upgrade.sh ]]; then
    printf '找不到程序升级脚本: %s\n' "$script_dir/upgrade.sh" >&2
    pause_if_interactive
    return 1
  fi
  while true; do
    rc=0
    finish_version_check || true
    menu_heading '主菜单 › 更新、模板与卸载 › 更新 vps-sub-meter'
    printf '  当前版本: %s%s\n\n' "${CUR_VSM_VER:-未知}" "${LATEST_VSM_VER:+  |  GitHub 最新: v$LATEST_VSM_VER}"
    if [[ $root != / ]]; then
      printf '沙箱模式下不支持执行宿主机程序升级。\n' >&2
      pause_if_interactive
      return 0
    fi
    menu_item 1 '检查升级兼容性（只读）'
    menu_item 2 '升级到最新官方 Release'
    menu_item 3 '升级到最新官方 Release（并覆盖部署模板）'
    menu_item 0 '返回上一级'
    choose 3 '选择升级操作' 1 || return 0
    case $answer in
      1)
        bash "$script_dir/upgrade.sh" --check || rc=$?
        pause_if_interactive
        continue
        ;;
      2)
        confirm '确认从 GitHub 最新签名 Release 升级 vps-sub-meter' 1 || continue
        bash "$script_dir/upgrade.sh" --release-only || rc=$?
        ;;
      3)
        confirm '确认升级 vps-sub-meter 并用新版覆盖现有部署模板' 2 || continue
        bash "$script_dir/upgrade.sh" --release-only --force-templates || rc=$?
        ;;
    esac
    if ((rc == 0)); then
      if "$interactive"; then
        printf '\n' >&2
        ask '升级完成，按回车重新加载新版菜单' '' || true
        cleanup
        exec "$prefix/usr/local/lib/vps-sub-meter/ly.sh"
      fi
      return 0
    fi
    pause_if_interactive
  done
}

update_cores_submenu() {
  local rc=0 use_latest=0 isolated=false
  if [[ ! -f $script_dir/cores.sh ]]; then
    printf '找不到内核更新脚本: %s\n' "$script_dir/cores.sh" >&2
    pause_if_interactive
    return 1
  fi
  while true; do
    rc=0
    use_latest=0
    isolated=false
    if [[ -e $config_path ]]; then
      isolated=$(vsm token status 2>/dev/null | jq -r '.isolated // false' 2>/dev/null || printf 'false')
    fi
    finish_version_check || true
    menu_heading '主菜单 › 更新、模板与卸载 › 更新代理内核'
    printf '  Xray 当前    : %s%s\n' "$XRAY_VERSION_LABEL" "${LATEST_XRAY_VER:+  |  GitHub 最新: $LATEST_XRAY_VER}"
    printf '  sing-box 当前: %s%s\n\n' "$SB_VERSION_LABEL" "${LATEST_SB_VER:+  |  GitHub 最新: $LATEST_SB_VER}"
    if [[ $isolated == true ]]; then
      printf '  %s\n\n' "$(paint 33 '当前已启用独立节点凭据模式：运行内核来自签名可吊销内核包。如需切回官方内核，请先在「2. 订阅凭据管理 (Token)」关闭独立节点凭据。')"
      menu_item 1 '更新当前版本的签名可吊销内核 (revocable-cores.sh) 并应用'
      menu_item 0 '返回上一级'
      choose 1 '选择操作' 0 || return 0
      if [[ $root != / || ! -x $script_dir/revocable-cores.sh ]]; then
        printf '请先升级到签名发行包。\n' >&2
      elif confirm '确认从当前签名发行包更新可吊销内核并执行 vsm apply' 1; then
        bash "$script_dir/revocable-cores.sh" && vsm apply || rc=$?
        if ((rc == 0)); then
          collect_core_and_versions
        fi
      else
        continue
      fi
      pause_if_interactive
      continue
    fi
    if ((HAS_XRAY_UPDATE || HAS_SB_UPDATE)) && [[ -n $LATEST_XRAY_VER || -n $LATEST_SB_VER ]]; then
      menu_item 1 '更新到脚本指定稳定版本'
      menu_item 2 '更新到 GitHub 最新 Release 版本'
      menu_item 0 '返回上一级'
      choose 2 '选择更新版本' 1 || return 0
      [[ $answer == 2 ]] && use_latest=1
    else
      menu_item 1 '更新 Xray 与 sing-box 内核到脚本指定版本'
      menu_item 0 '返回上一级'
      choose 1 '选择操作' 1 || return 0
    fi
    if [[ $root == / ]]; then
      local cores_opt=()
      if [[ -e $config_path ]]; then
        local cfg_cores
        cfg_cores=$(vsm plan --json 2>/dev/null | jq -r '[.required_cores[] | select(.enabled and (.name == "xray" or .name == "sing-box")) | .name] | join(",")' 2>/dev/null || true)
        [[ -n $cfg_cores ]] && cores_opt=(--cores "$cfg_cores")
      fi
      if ((use_latest)); then
        XRAY_VERSION="${LATEST_XRAY_VER:-}" SING_BOX_VERSION="${LATEST_SB_VER:-}" \
          bash "$script_dir/cores.sh" update "${cores_opt[@]}" || rc=$?
      else
        bash "$script_dir/cores.sh" update "${cores_opt[@]}" || rc=$?
      fi
    fi
    if ((rc == 0)); then
      collect_core_and_versions
      start_version_check_async
    fi
    pause_if_interactive
  done
}

update_cloudflared_menu() {
  if [[ $root != / ]]; then
    printf '沙箱模式下不支持更新 cloudflared。\n' >&2
  elif confirm '确认从 GitHub 更新 cloudflared 并切换现有连接器' 2; then
    if bash "$script_dir/argo.sh" update; then
      collect_core_and_versions
      start_version_check_async
    fi
  else
    return 0
  fi
  pause_if_interactive
}

manage_singbox_template_submenu() {
  local templates_dir="$prefix/etc/vps-sub-meter/templates"
  local pin_file="$templates_dir/sing-box-client-version"
  local active_file="$templates_dir/sing-box.json"
  local rc=0 pin_ver=''
  while true; do
    rc=0
    pin_ver='自动跟随 VPS 内核'
    if [[ -f $pin_file && ! -L $pin_file ]]; then
      pin_ver=$(tr -d '\r\n' <"$pin_file" 2>/dev/null || printf '未知')
      pin_ver="固定为 ${pin_ver}"
    fi
    menu_heading '主菜单 › 更新、模板与卸载 › 管理 sing-box 订阅模板'
    printf '  活动模板路径: %s\n' "$active_file"
    printf '  客户端版本模式: %s (当前内核 %s)\n\n' "$pin_ver" "$CUR_SB_VER"
    menu_item 1 '从最新签名发行包更新 sing-box 订阅模板'
    menu_item 2 '指定目标客户端版本 (如 1.14 / 1.15) 并重发模板'
    menu_item 3 '清除版本固定，恢复自动跟随 VPS 内核版本'
    menu_item 0 '返回上一级'
    choose 3 '选择模板操作' 0 || return 0
    case $answer in
      1)
        if [[ $root != / ]]; then
          printf '沙箱模式下不支持在线拉取模板。\n' >&2
          pause_if_interactive
          continue
        fi
        confirm '确认从最新签名发行包刷新 sing-box 订阅模板' 2 || continue
        bash "$script_dir/upgrade.sh" --templates-only || rc=$?
        pause_if_interactive
        ;;
      2)
        ask '输入 sing-box 客户端版本 (如 1.14 或 1.15，0 返回)' '1.14' || continue
        local target_ver=$answer
        if [[ ! $target_ver =~ ^1\.(0|[1-9][0-9]{0,3})(\.[0-9]+([-+][0-9A-Za-z.+-]+)?)?$ ]]; then
          printf '版本号格式无效，请输入如 1.14 或 1.15。\n' >&2
          pause_if_interactive
          continue
        fi
        confirm "确认将 sing-box 订阅模板固定为 ${target_ver} 并重新发布" 2 || continue
        mkdir -p -- "$templates_dir"
        printf '%s\n' "$target_ver" >"$pin_file"
        VSM_ROOT="$root" bash "$script_dir/cores.sh" template || rc=$?
        pause_if_interactive
        ;;
      3)
        confirm '确认移除版本固定文件并按当前 VPS 内核重新生成模板' 2 || continue
        rm -f -- "$pin_file"
        VSM_ROOT="$root" bash "$script_dir/cores.sh" template || rc=$?
        pause_if_interactive
        ;;
    esac
  done
}

uninstall_vsm() {
  local flags=() rc=0
  if [[ ! -f $script_dir/uninstall.sh ]]; then
    printf '找不到卸载脚本: %s\n' "$script_dir/uninstall.sh" >&2
    pause_if_interactive
    return 1
  fi
  while true; do
    rc=0
    menu_heading '主菜单 › 更新、模板与卸载 › 卸载 vps-sub-meter'
    menu_item 1 '彻底卸载（自动备份配置与账本到 /root）' 31
    menu_item 2 '卸载并保留配置与流量账本 (--keep-config)'
    menu_item 3 '卸载并保留配置、账本与代理内核 (--keep-config --keep-cores)'
    menu_item 0 '返回上一级'
    choose 3 '选择卸载模式' 0 || return 0
    case $answer in
      1) flags=() ;;
      2) flags=(--keep-config) ;;
      3) flags=(--keep-config --keep-cores) ;;
    esac
    bash "$script_dir/uninstall.sh" --root "$root" "${flags[@]}" || rc=$?
    case $rc in
      0) exit 0 ;;
      10) continue ;;
      *) pause_if_interactive ;;
    esac
  done
}

menu_update_uninstall() {
  while true; do
    finish_version_check || true
    menu_heading '主菜单 › 更新、模板与卸载'
    local vsm_label='更新 vps-sub-meter 程序'
    if ((HAS_VSM_UPDATE)) && [[ -n $LATEST_VSM_VER ]]; then
      vsm_label+=" $(paint '1;33' "(新版 v${LATEST_VSM_VER})")"
    fi
    local core_label='更新代理内核 (Xray / sing-box)'
    if ((HAS_XRAY_UPDATE || HAS_SB_UPDATE)); then
      core_label+=" $(paint '1;33' '(有新版)')"
    fi
    menu_item 1 "$vsm_label"
    menu_item 2 "$core_label"
    menu_item 3 '管理 sing-box 订阅模板'
    menu_item 4 '卸载 vps-sub-meter' 31
    local cf_label='更新 cloudflared'
    if ((HAS_CF_UPDATE)); then cf_label+=" $(paint '1;33' '(有新版)')"; fi
    menu_item 5 "$cf_label"
    menu_item 0 '返回主菜单'
    choose 5 '选择操作' 0 || return 0
    case $answer in
      1) upgrade_vsm_submenu || true ;;
      2) update_cores_submenu || true ;;
      3) manage_singbox_template_submenu || true ;;
      4) uninstall_vsm || true ;;
      5) update_cloudflared_menu ;;
    esac
  done
}

choose_main_noninteractive() {
  while ask '请输入编号（0–9 / a / i）' && [[ $answer != 0 ]]; do
    case ${answer,,} in
      [1-9]|a|i) answer=${answer,,}; return 0 ;;
      *) printf '请输入 0–9 之间的编号（或 a / i）。\n' >&2 ;;
    esac
  done
  return 1
}

main() {
  if ! command -v jq >/dev/null 2>&1; then
    printf '找不到 jq，请安装后再使用 ly。\n' >&2
    exit 2
  fi

  if "$interactive"; then
    trap cleanup EXIT
    trap 'cleanup; exit 130' INT TERM HUP
    trap 'winch_resized=1' WINCH
    enter_alt_screen
    start_version_check_async
  fi

  local need_collect=1 choice_rc=0
  while true; do
    if "$interactive"; then
      if ((need_collect)); then
        collect_dashboard_data
        need_collect=0
      fi
      finish_version_check || true
      render_main_menu
      read_main_choice
      choice_rc=$?
      case $choice_rc in
        1) exit 0 ;;
        2) continue ;;
        3) start_version_check_async; need_collect=1; continue ;;
      esac
      need_collect=1
    else
      render_main_menu
      choose_main_noninteractive || exit 0
    fi

    case $answer in
      1) menu_subscriptions ;;
      2) menu_tokens ;;
      3) menu_traffic ;;
      4) menu_nodes ;;
      5) menu_domain_cert ;;
      6) menu_argo ;;
      7) menu_deploy_diag ;;
      8) menu_ops_security ;;
      9) menu_update_uninstall ;;
      a) apply_config ;;
      i) initialize ;;
    esac
  done
}

main
