#!/usr/bin/env bash
{
set -euo pipefail

# Universal idempotent upgrade entrypoint for ALL versions:
#   - Gen 1: v1/v2 `sub-srv` + Caddy + `sing-box-yg` (/etc/sub-srv/config.conf)
#   - Gen 2: `sbctl` v0.0.1..v0.0.28 (/etc/sbctl/config.toml) + hybrid PQC/Argo
#   - Gen 3: `vps-sub-meter` v2.0.0+ (/etc/vps-sub-meter/config.toml)
#
# Signature placeholder replaced by prepare-installer.py in signed releases.
VSM_PUBLIC_KEY_PEM='@VSM_RELEASE_PUBLIC_KEY_PEM@'
# @VSM_RELEASE_CHECKS@
# @VSM_CORE_PATHS@
REPO_SLUG="xiaolingxiaoying/vps-sub-meter"

usage() {
  cat <<'EOF'
用法:
  sudo bash upgrade.sh [选项]

选项:
  --check             仅检查当前部署版本与迁移兼容性，不修改任何文件或服务
  --recover           从磁盘快照恢复中断的升级
  --local-dir <dir>   从本地构建目录升级（需包含 vps-sub-meter、scripts/、templates/）
  --from-source       从 GitHub 仓库拉取源码构建并升级（无需等待预编译 Release）
  --branch <name>     配合 --from-source 指定分支（默认 dev）
  --release-only     仅使用已签名的发行包，不回退为源码构建
  --templates-only   仅从签名发行包更新并发布 sing-box 订阅模板
  --force-templates   清除三个受支持模板的用户覆盖，恢复发行默认版本
  -h, --help          显示此帮助
EOF
}

CHECK_ONLY=0
RECOVER_ONLY=0
LOCAL_DIR=""
FROM_SOURCE=0
SOURCE_BRANCH="dev"
FORCE_TEMPLATES=0
RELEASE_ONLY=0
TEMPLATES_ONLY=0

while [[ $# -gt 0 ]]; do
  case "$1" in
    --check) CHECK_ONLY=1; shift ;;
    --recover) RECOVER_ONLY=1; shift ;;
    --local-dir) LOCAL_DIR=${2:?missing dir}; shift 2 ;;
    --from-source) FROM_SOURCE=1; shift ;;
    --branch) SOURCE_BRANCH=${2:?missing branch}; shift 2 ;;
    --force-templates) FORCE_TEMPLATES=1; shift ;;
    --release-only) RELEASE_ONLY=1; shift ;;
    --templates-only) TEMPLATES_ONLY=1; shift ;;
    -h|--help) usage; exit 0 ;;
    *) echo "未知参数: $1" >&2; usage >&2; exit 2 ;;
  esac
done

if [[ "$RELEASE_ONLY" -eq 1 && ( -n "$LOCAL_DIR" || "$FROM_SOURCE" -eq 1 ) ]]; then
  echo "--release-only 不能用于本地构建或源码升级。" >&2
  exit 2
fi
if ((TEMPLATES_ONLY)) && { ((CHECK_ONLY || RECOVER_ONLY || FROM_SOURCE || FORCE_TEMPLATES)) || [[ -n $LOCAL_DIR ]]; }; then
  echo '--templates-only 仅用于签名发行包。' >&2
  exit 2
fi

detect_local_generation() {
  local root=${1:-/}
  local prefix=${root%/}
  [[ "$root" == "/" ]] && prefix=""
  local mstate="${prefix}/var/lib/vps-sub-meter/migration-state.json"
  if [[ -f "$mstate" && ! -L "$mstate" && -r "$mstate" ]]; then
    local stage="" src=""
    if command -v jq >/dev/null 2>&1; then
      stage=$(jq -r '.stage // empty' "$mstate" 2>/dev/null || true)
      src=$(jq -r '.source_generation // empty' "$mstate" 2>/dev/null || true)
    else
      stage=$(awk -F'"' '/"stage"[[:space:]]*:/{print $4; exit}' "$mstate" 2>/dev/null || true)
      src=$(awk -F'"' '/"source_generation"[[:space:]]*:/{print $4; exit}' "$mstate" 2>/dev/null || true)
    fi
    if [[ "$stage" == "completed" ]]; then
      echo "v2"
      return 0
    elif [[ "$src" == "sbctl" || "$src" == "sub-srv-v1" ]]; then
      echo "$src"
      return 0
    fi
  fi
  if [[ -f "${prefix}/etc/vps-sub-meter/config.toml" && -f "${prefix}/var/lib/vps-sub-meter/current.json" ]]; then
    echo "v2"
  elif [[ -f "${prefix}/etc/vps-sub-meter/config.toml" ]]; then
    if [[ -f "${prefix}/etc/sbctl/config.toml" ]]; then
      echo "sbctl"
    elif [[ -f "${prefix}/etc/sub-srv/config.conf" ]]; then
      echo "sub-srv-v1"
    else
      echo "v2"
    fi
  elif [[ -f "${prefix}/etc/sbctl/config.toml" ]]; then
    echo "sbctl"
  elif [[ -f "${prefix}/etc/sub-srv/config.conf" ]]; then
    echo "sub-srv-v1"
  else
    echo "none"
  fi
}

create_verified_backup() (
  local root=${1:-/}
  local out_path=${2:?missing backup path}
  local prefix=${root%/}
  [[ "$root" == "/" ]] && prefix=""

  local rel_paths=() p match rel
  for p in etc/vps-sub-meter var/lib/vps-sub-meter etc/sbctl var/lib/sbctl \
           etc/sing-box usr/local/etc/xray usr/local/etc/sing-box-pqc \
           usr/local/etc/xray-sub var/lib/xray-sub etc/*argo-sub \
           etc/sub-srv var/lib/subsrv etc/s-box etc/letsencrypt/renewal; do
    for match in "${prefix}/${p}"; do
      if [[ -e "$match" || -L "$match" ]]; then
        rel="${match#${prefix}/}"
        rel_paths+=("$rel")
      fi
    done
  done
  [[ ${#rel_paths[@]} -gt 0 ]] || return 0

  mkdir -p "$(dirname "$out_path")" || return
  local meta_dir tmp_tar u active enabled cur_ver="none"
  meta_dir=$(mktemp -d) || return
  if ! tmp_tar=$(mktemp "$(dirname "$out_path")/.pre-vsm-upgrade.XXXXXX.tar.gz.tmp"); then
    rmdir -- "$meta_dir"
    return 1
  fi
  cleanup_backup_tmp() {
    rm -f -- "$tmp_tar"
    rm -rf -- "$meta_dir"
  }
  trap cleanup_backup_tmp EXIT

  if [[ -x "${prefix}/usr/local/bin/vps-sub-meter" ]]; then
    cur_ver=$("${prefix}/usr/local/bin/vps-sub-meter" --version 2>/dev/null | awk '{print $NF; exit}' || echo "unknown")
  fi
  {
    printf 'vsm_version=%s\n' "$cur_ver"
    printf 'recorded_at=%s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
    for rel in "${rel_paths[@]}"; do
      printf 'path=%s\n' "$rel"
    done
    if [[ "$root" == "/" ]] && command -v systemctl >/dev/null 2>&1; then
      for u in vps-sub-meter.service vps-sub-meter-xray.service vps-sub-meter-singbox.service \
               vps-sub-meter-argo.service sub-server.service caddy.service sb.service \
               sing-box.service sbctl.service sbctl-xray.service xray.service sing-box-pqc.service; do
        active=$(systemctl is-active "$u" 2>/dev/null) || active=${active:-inactive}
        enabled=$(systemctl is-enabled "$u" 2>/dev/null) || enabled=${enabled:-disabled}
        printf 'unit=%s active=%s enabled=%s\n' "$u" "${active%%$'\n'*}" "${enabled%%$'\n'*}"
      done
    fi
  } >"${meta_dir}/upgrade-snapshot-meta.txt" || return

  (
    umask 077
    tar -czf "$tmp_tar" -C "$root" "${rel_paths[@]}" -C "$meta_dir" upgrade-snapshot-meta.txt
  ) || return
  local list_out
  list_out=$(tar -tzf "$tmp_tar") || return
  grep -Fxq 'upgrade-snapshot-meta.txt' <<<"$list_out" || return
  for rel in "${rel_paths[@]}"; do
    grep -Fxq -e "$rel" -e "$rel/" <<<"$list_out" || return
  done
  chmod 0600 "$tmp_tar" || return
  mv -f "$tmp_tar" "$out_path"
)

# Files and units this upgrade owns or migrates. Keep this list scoped so that
# restoring a failed upgrade cannot replace another application's state.
capture_upgrade_rollback() {
  local root=$1 snapshot=$2 generation=$3 prefix=${1%/}
  local unit active enabled rel file family table
  local -a paths=(
    etc/vps-sub-meter usr/local/lib/vps-sub-meter
    usr/local/bin/{vps-sub-meter,vsm,ly,.vps-sub-meter.new,.vsm.new}
    var/lib/vps-sub-meter/{host-state,serve-auth,current,applied-config,cert-renew-status,migration-state,traffic-state}.json
    var/lib/vps-sub-meter/runtime/traffic-state.json
    var/lib/vps-sub-meter/{certificates,generations,.migration-stage}
    etc/letsencrypt/renewal-hooks/deploy/vps-sub-meter-deploy-hook
    etc/cloudflared/vps-sub-meter-argo.{token,yml}
  )
  local -a managed=(
    vps-sub-meter.service vps-sub-meter-xray.service vps-sub-meter-singbox.service
    vps-sub-meter-cert-renew.service vps-sub-meter-cert-renew.timer vps-sub-meter-argo.service
  )
  local -a legacy=() present=()
  if [[ $generation == sbctl ]]; then
    legacy=(
      xray.service sing-box-pqc.service hy2-porthop.service xray-sub.service
      sbctl-http.socket sbctl.service sing-box.service sbctl-xray.service
      sbctl-recover.service sbctl-accounting-reset.{timer,service}
      sbctl-credential-rotate.{timer,service} cloudflared-sbctl.service
    )
    mapfile -t -O "${#legacy[@]}" legacy < <(
      systemctl list-unit-files 'sbctl*' '*argo-sub*' --no-legend 2>/dev/null | awk '{print $1}' || true
    )
    paths+=(usr/local/bin/sbctl
      etc/letsencrypt/renewal-hooks/deploy/{sbctl-certificate-deploy-hook,xray-sub-reload})
    for file in "$prefix"/etc/letsencrypt/renewal/*.conf; do
      if [[ -f $file ]] && grep -Fq /var/lib/sbctl/acme-webroot "$file"; then
        paths+=("${file#"$prefix"/}")
      fi
    done
  elif [[ $generation == sub-srv-v1 ]]; then
    legacy=(
      sub-server.service caddy.service refresh-sub-copy.{timer,service}
      reset-tx-baseline.{timer,service} sync-caddy-cert-to-singbox.{timer,service}
      sb.service sing-box.service
    )
  fi

  mkdir -m 0700 -- "$snapshot" || return
  for unit in "${managed[@]}"; do paths+=("etc/systemd/system/$unit"); done
  local -A seen=()
  for unit in "${managed[@]}" "${legacy[@]}"; do
    [[ $unit =~ ^[[:alnum:]_.@-]+$ && -z ${seen[$unit]+x} ]] || continue
    seen[$unit]=1
    active=$(systemctl is-active "$unit" 2>/dev/null) || active=inactive
    enabled=$(systemctl is-enabled "$unit" 2>/dev/null) || enabled=disabled
    printf '%s\t%s\t%s\n' "$unit" "$active" "$enabled" >>"$snapshot/units" || return
  done
  for rel in "${paths[@]}"; do
    if [[ -e "$prefix/$rel" || -L "$prefix/$rel" ]]; then present+=("$rel"); fi
  done
  printf '%s\0' "${paths[@]}" >"$snapshot/paths" || return
  tar -czf "$snapshot/files.tar.gz" -C "$root" \
    --null --files-from=<(for rel in "${present[@]}"; do printf '%s\0' "$rel"; done) || return
  tar -tzf "$snapshot/files.tar.gz" >/dev/null || return

  if [[ -f "$prefix/var/lib/vps-sub-meter/host-state.json" ]]; then
    jq -r '.ufw_rules[]?' "$prefix/var/lib/vps-sub-meter/host-state.json" >"$snapshot/ufw" || return
  else
    : >"$snapshot/ufw" || return
  fi
  if nft list tables >"$snapshot/nft-tables" 2>/dev/null; then
    {
      printf '%s\n' 'inet vps_sub_meter_hy2'
      if [[ $generation == sbctl ]]; then
        printf '%s\n' 'inet sbctl_hy2' 'ip hy2_porthop'
      fi
    } >"$snapshot/nft-owned" || return
    while read -r family table; do
      if grep -Fxq "table $family $table" "$snapshot/nft-tables"; then
        nft list table "$family" "$table" >"$snapshot/$table.nft" || return
      fi
    done <"$snapshot/nft-owned"
  fi
}

restore_upgrade_rollback() {
  local root=$1 snapshot=$2 touched=$3 published=$4 prefix=${1%/}
  local unit active enabled current rel family table failed=0 files_ok=1
  local -a ufw_rules
  # Verify the archive before replacing anything so it remains usable after a failed restore.
  tar -tzf "$snapshot/files.tar.gz" >/dev/null || return

  if ((touched)); then
    while IFS=$'\t' read -r unit active enabled; do
      if [[ $unit == vps-sub-meter* ]] && systemctl is-active --quiet "$unit"; then
        systemctl stop "$unit" || failed=1
      fi
      current=$(systemctl is-enabled "$unit" 2>/dev/null) || current=disabled
      if [[ $current != "$enabled" ]]; then
        case $current in
          enabled) systemctl disable "$unit" || failed=1 ;;
          enabled-runtime) systemctl disable --runtime "$unit" || failed=1 ;;
        esac
      fi
    done <"$snapshot/units"
  fi
  if ((published)); then
    mapfile -t ufw_rules <"$snapshot/ufw"
    VSM_ROOT="$root" bash "$prefix/usr/local/lib/vps-sub-meter/net.sh" sync-ufw "${ufw_rules[@]}" || failed=1
  fi

  while IFS= read -r -d '' rel; do
    rm -rf --one-file-system -- "$prefix/$rel" || { failed=1; files_ok=0; }
  done <"$snapshot/paths"
  tar -xzf "$snapshot/files.tar.gz" -C "$root" --same-permissions || { failed=1; files_ok=0; }

  if ((touched && files_ok)); then
    systemctl daemon-reload || failed=1
    while IFS=$'\t' read -r unit active enabled; do
      current=$(systemctl is-enabled "$unit" 2>/dev/null) || current=disabled
      if [[ $current != "$enabled" ]]; then
        case $enabled in
          enabled) systemctl enable "$unit" || failed=1 ;;
          enabled-runtime) systemctl enable --runtime "$unit" || failed=1 ;;
        esac
      fi
      if [[ $active == active ]] && ! systemctl is-active --quiet "$unit"; then
        systemctl start "$unit" || failed=1
      fi
    done <"$snapshot/units"
    if [[ -f "$snapshot/nft-owned" ]]; then
      local nft_commands saved
      while read -r family table; do
        nft_commands=''
        saved="$snapshot/$table.nft"
        if nft list table "$family" "$table" >"$snapshot/nft-current" 2>/dev/null; then
          if [[ -f "$saved" ]] && cmp -s "$snapshot/nft-current" "$saved"; then continue; fi
          nft_commands="delete table $family $table"$'\n'
        fi
        if [[ -f "$saved" ]]; then nft_commands+="$(cat "$saved")"$'\n'; fi
        if [[ -n $nft_commands ]]; then nft -f - <<<"$nft_commands" || failed=1; fi
      done <"$snapshot/nft-owned"
    fi
  fi
  return "$failed"
}

finish_upgrade() {
  local status=$1 root=$2 keep_work=0
  trap - EXIT
  # Leave the recovery archive on disk if restoring the previous version fails.
  if ((status && UPGRADE_ROLLBACK)); then
    echo "升级失败，正在恢复升级前的项目文件与服务..." >&2
    if ! recover_saved_upgrade "$root" "$ROLLBACK_DIR"; then
      echo "升级回滚未完成，恢复快照保留于 $ROLLBACK_DIR，升级前备份位于 $BACKUP。" >&2
      keep_work=1
    else
      echo "已恢复升级前的项目文件与服务。" >&2
    fi
  fi
  if [[ -n ${upgrade_console_fd:-} ]]; then
    cat "$WORK_DIR/deployment.log" >&"$upgrade_console_fd" || true
  fi
  if ((!keep_work)); then
    if [[ -n ${ROLLBACK_STAGE:-} ]]; then rm -rf -- "$ROLLBACK_STAGE"; fi
    rm -rf -- "$WORK_DIR"
  fi
  exit "$status"
}

buffer_deployment_output() {
  # SSH can close stdout/stderr at the same time as SIGHUP during a restart.
  exec {upgrade_console_fd}>&1
  exec >"$WORK_DIR/deployment.log" 2>&1
}

recover_saved_upgrade() {
  local root=$1 snapshot=$2 touched=0 published=0 prefix=${1%/}
  [[ -d "$snapshot" && ! -L "$snapshot" ]] || return 2
  if [[ -e "$snapshot/touched-services" ]]; then touched=1; fi
  if [[ -e "$snapshot/firewall-phase" ]]; then published=1; fi
  if [[ -e "$prefix/var/lib/vps-sub-meter/.apply-rollback.json" ]]; then
    "$prefix/usr/local/bin/vps-sub-meter" recover || return
  fi
  restore_upgrade_rollback "$root" "$snapshot" "$touched" "$published" || return
  rm -rf -- "$snapshot"
}

caddy_is_shared() {
  local caddyfile=${1:?} domain=${2:-}
  [[ -r "$caddyfile" ]] || return 1
  local hosts
  hosts=$(awk '
    /^[[:space:]]*#/ || /^[[:space:]]*$/ { next }
    /^[[:space:]]*[A-Za-z0-9.*,:/_-]+[[:space:]]*\{/ {
      h=$1; gsub(/,$/, "", h); gsub(/^https?:\/\//, "", h); sub(/:.*/, "", h);
      if (h != "" && h !~ /^:/ && h !~ /^\(/ ) print tolower(h)
    }
  ' "$caddyfile" | sort -u)
  [[ -n "$hosts" ]] || return 1
  if [[ -z "$domain" ]]; then
    return 0
  fi
  local lower_dom
  lower_dom=$(printf '%s' "$domain" | tr '[:upper:]' '[:lower:]')
  if grep -qxv "$lower_dom" <<<"$hosts"; then
    return 0
  fi
  return 1
}

check_format_iec() {
  awk -v b="${1:-0}" 'BEGIN {
    if (b >= 1099511627776) printf "%.2f TiB", b/1099511627776;
    else if (b >= 1073741824) printf "%.2f GiB", b/1073741824;
    else if (b >= 1048576) printf "%.2f MiB", b/1048576;
    else if (b >= 1024) printf "%.2f KiB", b/1024;
    else printf "%.0f B", b;
  }'
}

check_svc_state() {
  local unit=$1 st
  if ! command -v systemctl >/dev/null 2>&1; then
    printf '未知'
    return 0
  fi
  st=$(systemctl is-active "$unit" 2>/dev/null || true)
  case "$st" in
    active) printf '运行中' ;;
    activating|reloading) printf '启动中' ;;
    failed) printf '异常' ;;
    inactive|dead|'') printf '未运行' ;;
    *) printf '%s' "$st" ;;
  esac
}

check_toml_val() {
  local file=$1 key=$2
  [[ -r "$file" ]] || return 0
  awk -F'=' -v k="$key" '
    $1 ~ "^[[:space:]]*" k "[[:space:]]*$" {
      v=$2
      sub(/#.*/, "", v)
      gsub(/^[[:space:]]+|[[:space:]]+$/, "", v)
      gsub(/^"|"$|^'\''|'\''$/, "", v)
      print v
      exit
    }' "$file" 2>/dev/null || true
}

run_upgrade_check() {
  local use_color=0
  if [[ -t 1 && ${TERM:-dumb} != dumb && -z ${NO_COLOR:-} ]]; then
    use_color=1
  fi
  c_paint() {
    if ((use_color)); then
      printf '\033[%sm%s\033[0m' "$1" "$2"
    else
      printf '%s' "$2"
    fi
  }

  local py_out="" py_rc=0 gen="" domain="" public_ip="" interface="" tokens_preserved=""
  local argo_enabled="" extra_https_port="" acc_rx="" acc_tx=""
  if [[ -r /usr/local/lib/vps-sub-meter/migrate_legacy.py ]] && command -v python3 >/dev/null 2>&1; then
    set +e
    py_out=$(python3 /usr/local/lib/vps-sub-meter/migrate_legacy.py --root / --check --json 2>/dev/null)
    py_rc=$?
    if [[ "$py_rc" -ne 0 && "$py_rc" -ne 3 ]]; then
      py_out=$(python3 /usr/local/lib/vps-sub-meter/migrate_legacy.py --root / --check 2>/dev/null)
      py_rc=$?
    fi
    set -e
    if [[ "$py_rc" -eq 3 ]]; then
      echo "未检测到任何历史或现行部署（/etc/vps-sub-meter、/etc/sbctl 或 /etc/sub-srv），请使用 install.sh 进行全新安装。" >&2
      exit 3
    fi
    if [[ "$py_rc" -eq 0 && -n "$py_out" ]]; then
      local parsed=""
      if parsed=$(python3 -c '
import json, sys
try:
    d = json.loads(sys.stdin.read())
except Exception:
    raise SystemExit(1)
if not isinstance(d, dict) or not d.get("generation"):
    raise SystemExit(1)
def clean(v):
    if v is None: return ""
    if isinstance(v, bool): return "true" if v else "false"
    return str(v).replace("\x1f", " ").replace("\n", " ").replace("\r", "")
fields = [
    d.get("generation", ""),
    d.get("domain", ""),
    d.get("public_ip", ""),
    d.get("interface", ""),
    d.get("tokens_preserved", ""),
    d.get("argo_enabled", ""),
    d.get("extra_https_port", ""),
    d.get("traffic_acc_rx", ""),
    d.get("traffic_acc_tx", ""),
]
print("\x1f".join(clean(x) for x in fields))
' <<<"$py_out" 2>/dev/null); then
        IFS=$'\x1f' read -r gen domain public_ip interface tokens_preserved argo_enabled extra_https_port acc_rx acc_tx <<<"$parsed"
      fi
    fi
  fi

  if [[ -z "$gen" ]]; then
    gen=$(detect_local_generation)
  fi
  if [[ "$gen" == "none" ]]; then
    echo "未检测到任何历史或现行部署（/etc/vps-sub-meter、/etc/sbctl 或 /etc/sub-srv），请使用 install.sh 进行全新安装。" >&2
    exit 3
  fi

  local gen_label="" cfg_file="" conclusion=""
  case "$gen" in
    v2)
      gen_label="vps-sub-meter v2（现行架构）"
      cfg_file="/etc/vps-sub-meter/config.toml"
      conclusion="检查通过：当前为现行 v2 部署，支持就地平滑升级。"
      ;;
    sbctl)
      gen_label="sbctl 历史部署（Gen 2）"
      cfg_file="/etc/sbctl/config.toml"
      conclusion="检查通过：支持从 sbctl 事务化平滑迁移至 vps-sub-meter v2。"
      ;;
    sub-srv-v1)
      gen_label="sub-srv 早期部署（Gen 1）"
      cfg_file="/etc/sub-srv/config.conf"
      conclusion="检查通过：支持从 sub-srv 自动迁移配置、凭据与流量账本至 v2。"
      ;;
    *)
      gen_label="$gen"
      cfg_file="未知"
      conclusion="检查通过：支持平滑升级。"
      ;;
  esac

  local cur_vsm="" latest_vsm="" latest_note="" eff_url=""
  if [[ -x /usr/local/bin/vps-sub-meter ]]; then
    cur_vsm=$(/usr/local/bin/vps-sub-meter --version 2>/dev/null | awk '{print $NF; exit}' || true)
    cur_vsm=${cur_vsm#v}
  fi
  if command -v curl >/dev/null 2>&1; then
    eff_url=$(curl -fsSLI --connect-timeout 3 --max-time 5 -o /dev/null -w '%{url_effective}' \
      "https://github.com/${REPO_SLUG}/releases/latest" 2>/dev/null || true)
    if [[ "$eff_url" == */releases/tag/* ]]; then
      latest_vsm=${eff_url##*/releases/tag/}
      latest_vsm=${latest_vsm%%\?*}
      latest_vsm=${latest_vsm#v}
    fi
  fi
  if [[ -n "$latest_vsm" && -n "$cur_vsm" ]]; then
    if [[ "$latest_vsm" == "$cur_vsm" ]]; then
      latest_note="$(c_paint 32 "v${latest_vsm}（已是最新 Release）")"
    elif [[ "$(printf '%s\n%s\n' "$latest_vsm" "$cur_vsm" | sort -V 2>/dev/null | tail -n1)" == "$latest_vsm" ]]; then
      latest_note="$(c_paint '1;33' "v${latest_vsm}（发现新版本，可升级）")"
    else
      latest_note="v${latest_vsm}（当前版本高于最新 Release）"
    fi
  elif [[ -n "$latest_vsm" ]]; then
    latest_note="v${latest_vsm}"
  else
    latest_note="$(c_paint 33 '暂未检测到已签名 Release（请使用 --from-source 显式源码编译）')"
  fi

  echo ""
  c_paint '1;36' "================================================"
  echo ""
  c_paint '1;36' "  vps-sub-meter 升级与迁移检查（只读）"
  echo ""
  c_paint '1;36' "================================================"
  echo ""
  echo ""
  c_paint '1;36' "[当前部署]"
  echo ""
  printf '  部署代际：%s\n' "$gen_label"
  printf '  配置文件：%s\n' "$cfg_file"

  if [[ "$gen" == "v2" ]]; then
    local status_json="" sub_addr="" sub_proto="" iface="" traffic_line="" gen_id="" argo_line=""
    local xray_ver="未安装" sb_ver="未安装" xray_st sb_st vsm_st
    if [[ -x /usr/local/bin/vps-sub-meter ]]; then
      status_json=$(/usr/local/bin/vps-sub-meter --root / status --json 2>/dev/null || true)
    fi
    if [[ -n "$status_json" ]] && command -v python3 >/dev/null 2>&1; then
      local s_parsed=""
      if s_parsed=$(python3 -c '
import json, sys
try:
    s = json.loads(sys.stdin.read())
except Exception:
    raise SystemExit(1)
t = s.get("traffic") or {}
g = s.get("generation") or {}
print("\x1f".join(str(x).replace("\x1f", " ") for x in [
    s.get("address", ""),
    "true" if s.get("https_enabled") else "false",
    s.get("interface", ""),
    t.get("upload_bytes", 0),
    t.get("download_bytes", 0),
    t.get("total_used_bytes", 0),
    t.get("monthly_limit_bytes", 0),
    g.get("id", ""),
    len(g.get("direct_nodes") or []),
    "true" if s.get("argo_enabled") else "false",
]))
' <<<"$status_json" 2>/dev/null); then
        local https_on up_b down_b tot_b lim_b node_cnt argo_on
        IFS=$'\x1f' read -r sub_addr https_on iface up_b down_b tot_b lim_b gen_id node_cnt argo_on <<<"$s_parsed"
        if [[ "$https_on" == "true" ]]; then
          sub_proto="https://${sub_addr} (HTTPS)"
        else
          sub_proto="仅本机 HTTP (127.0.0.1)"
        fi
        local lim_disp
        lim_disp=$( [[ "$lim_b" =~ ^[0-9]+$ && "$lim_b" -gt 0 ]] && check_format_iec "$lim_b" || printf '不限' )
        traffic_line="$(check_format_iec "$tot_b") / ${lim_disp}（上传 $(check_format_iec "$up_b") / 下载 $(check_format_iec "$down_b")）"
        if [[ "$argo_on" == "true" ]]; then
          argo_line="已启用 [$(check_svc_state vps-sub-meter-argo.service)]"
        else
          argo_line="未启用"
        fi
      fi
    fi

    if [[ -z "$sub_proto" && -r /etc/vps-sub-meter/config.toml ]]; then
      local cfg_dom cfg_ip cfg_if
      cfg_dom=$(check_toml_val /etc/vps-sub-meter/config.toml domain)
      cfg_ip=$(check_toml_val /etc/vps-sub-meter/config.toml public_ip)
      cfg_if=$(check_toml_val /etc/vps-sub-meter/config.toml interface)
      iface=${iface:-$cfg_if}
      if [[ -n "$cfg_dom" ]]; then
        sub_proto="https://${cfg_dom} (HTTPS)"
      elif [[ -n "$cfg_ip" ]]; then
        sub_proto="仅本机 HTTP (127.0.0.1)"
      fi
    fi

    if ! declare -F vsm_version_label >/dev/null; then
      local core_helper="$(dirname -- "${BASH_SOURCE[0]}")/core-paths.sh"
      if [[ ! -r $core_helper ]]; then core_helper=/usr/local/lib/vps-sub-meter/core-paths.sh; fi
      if [[ -r $core_helper ]]; then . "$core_helper"; fi
    fi
    if declare -F vsm_version_label >/dev/null; then
      local xray_bin='' sb_bin='' token_isolated=false
      if [[ -x /usr/local/bin/vps-sub-meter ]]; then
        token_isolated=$(/usr/local/bin/vps-sub-meter --root / token status 2>/dev/null | jq -r '.isolated // false' 2>/dev/null || printf 'false')
      fi
      if [[ $token_isolated == true && -x /usr/local/lib/vps-sub-meter/revocable/xray ]]; then
        xray_bin=/usr/local/lib/vps-sub-meter/revocable/xray
      else
        xray_bin=$(vsm_installed_core / xray || true)
      fi
      if [[ $token_isolated == true && -x /usr/local/lib/vps-sub-meter/revocable/sing-box ]]; then
        sb_bin=/usr/local/lib/vps-sub-meter/revocable/sing-box
      else
        sb_bin=$(vsm_installed_core / sing-box || true)
      fi
      xray_ver=$(vsm_version_label xray vps-sub-meter-xray.service "$xray_bin")
      sb_ver=$(vsm_version_label sing-box vps-sub-meter-singbox.service "$sb_bin")
    fi
    vsm_st=$(check_svc_state vps-sub-meter.service)
    xray_st=$(check_svc_state vps-sub-meter-xray.service)
    sb_st=$(check_svc_state vps-sub-meter-singbox.service)

    printf '  当前版本：%s\n' "${cur_vsm:+v${cur_vsm} [${vsm_st}]}"
    printf '  最新版本：%s\n' "$latest_note"
    [[ -n "$sub_proto" ]] && printf '  订阅地址：%s\n' "$sub_proto"
    [[ -n "$iface" ]] && printf '  监控网卡：%s\n' "$iface"
    [[ -n "$traffic_line" ]] && printf '  本期流量：%s\n' "$traffic_line"
    if [[ -n "$gen_id" ]]; then
      printf '  当前批次：%s (%s 个直连节点)\n' "$gen_id" "${node_cnt:-0}"
    fi
    [[ -n "$argo_line" ]] && printf '  Argo 隧道：%s\n' "$argo_line"
    printf '  代理内核：Xray %s [%s]  |  sing-box %s [%s]\n' "$xray_ver" "$xray_st" "$sb_ver" "$sb_st"
  else
    printf '  目标版本：%s\n' "$latest_note"
    if [[ -n "$domain" ]]; then
      printf '  订阅域名：%s (HTTPS)\n' "$domain"
    elif [[ -n "$public_ip" ]]; then
      printf '  公网地址：%s (IP / HTTP 模式)\n' "$public_ip"
    fi
    [[ -n "$interface" ]] && printf '  监控网卡：%s\n' "$interface"
    [[ -n "$tokens_preserved" ]] && printf '  保留凭据：%s 个有效订阅凭据\n' "$tokens_preserved"
    if [[ "$acc_rx" =~ ^[0-9]+$ && "$acc_tx" =~ ^[0-9]+$ ]]; then
      printf '  历史流量：上传 %s / 下载 %s（自动继承）\n' "$(check_format_iec "$acc_rx")" "$(check_format_iec "$acc_tx")"
    fi
    if [[ "$argo_enabled" == "true" ]]; then
      printf '  Argo 隧道：已启用（将自动迁移隧道配置与 Token）\n'
    elif [[ -n "$argo_enabled" ]]; then
      printf '  Argo 隧道：未启用\n'
    fi
    [[ -n "$extra_https_port" ]] && printf '  额外端口：%s\n' "$extra_https_port"
  fi

  echo ""
  c_paint '1;36' "[升级 / 迁移计划]"
  echo ""
  echo "  1. 升级前自动备份现有配置与账本至 /root/pre-vsm-upgrade-<UTC>.tar.gz"
  if [[ "$gen" == "v2" ]]; then
    echo "  2. 更新主程序、交互菜单 (ly / vsm) 与运维脚本库，默认保留现有配置与模板"
  else
    echo "  2. 安装 vps-sub-meter v2 并事务化迁移节点密钥、订阅凭据、证书与流量账本"
  fi
  echo "  3. 检查官方 Xray / sing-box 内核版本（默认保留宿主机 sysctl 网络参数）"
  echo "  4. 执行 vsm apply 双内核校验配置并平滑重启服务，随后停用旧版残留单元"

  echo ""
  c_paint '1;36' "[检查结论]"
  echo ""
  echo "  $(c_paint 32 "$conclusion")"
  echo "  本次仅执行只读检查，未修改任何文件或运行中的服务。"
  echo ""
  echo "  执行升级："
  echo "    sudo /usr/local/lib/vps-sub-meter/upgrade.sh"
  echo "  历史版本请从官方 Release 获取带发布公钥的 upgrade.sh，再在本地执行。"
  echo ""
}

if [[ "${VSM_UPGRADE_SOURCE_ONLY:-0}" == 1 ]]; then
  return 0
fi

if [[ "$CHECK_ONLY" -eq 1 ]]; then
  run_upgrade_check
  exit 0
fi

# Default upgrade MUST use signed precompiled release artifacts; source builds require explicit --from-source.
if [[ "$RECOVER_ONLY" -eq 0 && -z "$LOCAL_DIR" && "$FROM_SOURCE" -eq 0 && "$VSM_PUBLIC_KEY_PEM" == @* ]]; then
  echo "此升级脚本未嵌入发布公钥，无法验证 Release 工件。请使用可信来源的 Release 升级脚本，或显式附加 --from-source。" >&2
  exit 2
fi

if [[ "${EUID}" -ne 0 ]]; then
  echo "请使用 sudo / root 运行 upgrade.sh" >&2
  exit 2
fi

if [[ ! -r /etc/os-release ]]; then
  echo "无法识别操作系统" >&2
  exit 2
fi
. /etc/os-release
case "${ID}" in
  debian|ubuntu) ;;
  *) echo "仅支持 Debian 或 Ubuntu" >&2; exit 2 ;;
esac

EXISTING_GEN=$(detect_local_generation)
ROLLBACK_DIR=/var/lib/vps-sub-meter/.upgrade-rollback
if ((TEMPLATES_ONLY)) && [[ $EXISTING_GEN != v2 || ! -x /usr/local/bin/vps-sub-meter ]]; then
  echo '仅支持为已安装的 vps-sub-meter 部署更新订阅模板。' >&2
  exit 3
fi
if [[ "$EXISTING_GEN" == "none" && ! -d "$ROLLBACK_DIR" && $RECOVER_ONLY -eq 0 ]]; then
  echo "未检测到任何历史或现行部署（/etc/vps-sub-meter、/etc/sbctl 或 /etc/sub-srv）。请使用 install.sh 全新安装。" >&2
  exit 3
fi

# Ignore a hangup from the SSH session before any recovery or service switch.
trap '' HUP
if [[ -n ${SSH_CONNECTION:-} ]]; then
  read -r ssh_peer _ ssh_local _ <<<"$SSH_CONNECTION"
  public_ip=$(check_toml_val /etc/vps-sub-meter/config.toml public_ip || true)
  if [[ $ssh_peer == 127.* || $ssh_peer == ::1 || $ssh_peer == "$ssh_local" || $ssh_peer == "$public_ip" ]] ||
    ip -o addr show 2>/dev/null | awk -v peer="$ssh_peer" '{split($4,a,"/"); if(a[1]==peer) found=1} END {exit !found}'; then
    echo '警告：此 SSH 连接来自本机或节点 IP。重启代理可能断开会话，建议使用直连或备用线路。' >&2
  fi
fi

WORK_DIR=$(mktemp -d)
UPGRADE_ROLLBACK=0
ROLLBACK_STAGE=""
trap 'finish_upgrade "$?" /' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

if ((RECOVER_ONLY)); then
  if [[ ! -d "$ROLLBACK_DIR" ]]; then
    echo '当前无待恢复的程序升级。'
    exit 0
  fi
  lock_helper=/usr/local/lib/vps-sub-meter/operation-lock.sh
  if [[ ! -f "$lock_helper" ]]; then lock_helper="$(dirname -- "$0")/operation-lock.sh"; fi
  . "$lock_helper"
  vsm_lock_operation / upgrade
  if [[ -d "$ROLLBACK_DIR" ]]; then
    buffer_deployment_output
    recover_saved_upgrade / "$ROLLBACK_DIR"
    echo '已恢复上次程序升级前的部署。'
  else
    echo '当前无待恢复的程序升级。'
  fi
  exit 0
fi

# Serialize the packaging phase separately from the deployment mutation phase.
exec {upgrade_lock_fd}>/run/lock/vps-sub-meter-upgrade.lock
if ! flock -n "$upgrade_lock_fd"; then
  echo "另一项升级正在运行。" >&2
  exit 2
fi

if ((!TEMPLATES_ONLY)); then
  apt-get update -qq
  DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
    ca-certificates curl jq openssl socat tar unzip nftables iproute2 >/dev/null
fi

STAGE_DIR=""
if [[ -n "$LOCAL_DIR" ]]; then
  STAGE_DIR="$LOCAL_DIR"
elif [[ "$FROM_SOURCE" -eq 1 ]]; then
  DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
    build-essential git pkg-config >/dev/null
  if ! command -v cargo >/dev/null 2>&1; then
    export RUSTUP_HOME="$WORK_DIR/rustup"
    export CARGO_HOME="$WORK_DIR/cargo"
    curl --proto '=https' --tlsv1.2 -fsSL https://sh.rustup.rs \
      | sh -s -- -y --profile minimal --no-modify-path >/dev/null
    export PATH="$CARGO_HOME/bin:$PATH"
  fi
  git clone --depth 1 --branch "$SOURCE_BRANCH" "https://github.com/${REPO_SLUG}.git" "$WORK_DIR/src"
  (
    cd "$WORK_DIR/src"
    CARGO_TARGET_DIR="$WORK_DIR/target" cargo build --release --locked --no-default-features
  )
  STAGE_DIR="$WORK_DIR/stage"
  mkdir -p "$STAGE_DIR"
  install -m 0755 "$WORK_DIR/target/release/vps-sub-meter" "$STAGE_DIR/vps-sub-meter"
  cp -r "$WORK_DIR/src/scripts" "$WORK_DIR/src/templates" "$STAGE_DIR/"
else
  case "$(dpkg --print-architecture)" in
    amd64|arm64) arch=$(dpkg --print-architecture) ;;
    *) echo "仅支持 amd64 和 arm64" >&2; exit 2 ;;
  esac
  manifest_url=${VSM_MANIFEST_URL:-"https://github.com/${REPO_SLUG}/releases/latest/download/manifest-${arch}.json"}
  curl --fail --globoff --location --silent --show-error "$manifest_url" >"$WORK_DIR/manifest.json"
  jq -S -c 'del(.signature)' "$WORK_DIR/manifest.json" | tr -d '\r\n' >"$WORK_DIR/canonical.json"
  jq -r '.signature' "$WORK_DIR/manifest.json" | base64 -d >"$WORK_DIR/signature.bin"
  printf '%s\n' "$VSM_PUBLIC_KEY_PEM" >"$WORK_DIR/public-key.pem"

  if ! openssl pkeyutl -verify -pubin -inkey "$WORK_DIR/public-key.pem" -rawin \
    -in "$WORK_DIR/canonical.json" -sigfile "$WORK_DIR/signature.bin" >/dev/null 2>&1; then
    echo "release manifest 签名校验失败，已中止升级。" >&2
    exit 2
  fi

  schema=$(jq -er '.schema' "$WORK_DIR/manifest.json")
  [[ "$schema" == 1 ]] || { echo "不支持的 manifest schema: $schema" >&2; exit 2; }

  release_version=$(jq -er '.vps_sub_meter.version | strings' "$WORK_DIR/manifest.json")
  check_release_version "$release_version" /usr/local/bin/vps-sub-meter

  bundle_url=$(jq -r '.bundle.url // empty' "$WORK_DIR/manifest.json")
  bundle_sha=$(jq -r '.bundle.sha256 // empty' "$WORK_DIR/manifest.json")

  if ((!TEMPLATES_ONLY)); then
    bin_url=$(jq -er '.vps_sub_meter.url' "$WORK_DIR/manifest.json")
    bin_sha=$(jq -er '.vps_sub_meter.sha256' "$WORK_DIR/manifest.json")
    curl --fail --location --silent --show-error "$bin_url" >"$WORK_DIR/vps-sub-meter"
    printf '%s  %s\n' "$bin_sha" "$WORK_DIR/vps-sub-meter" | sha256sum --check --status
    check_release_binary_arch "$WORK_DIR/vps-sub-meter" "$arch"
    chmod 0755 "$WORK_DIR/vps-sub-meter"
  fi

  if [[ -n "$bundle_url" && -n "$bundle_sha" ]]; then
    curl --fail --location --silent --show-error "$bundle_url" >"$WORK_DIR/bundle.tar.gz"
    printf '%s  %s\n' "$bundle_sha" "$WORK_DIR/bundle.tar.gz" | sha256sum --check --status
    tar -xzf "$WORK_DIR/bundle.tar.gz" -C "$WORK_DIR"
  fi
  if ((!TEMPLATES_ONLY)); then
    need_revocable=0
    if [[ -d /usr/local/lib/vps-sub-meter/revocable ]]; then
      need_revocable=1
    elif [[ -x /usr/local/bin/vps-sub-meter ]] \
      && [[ $(/usr/local/bin/vps-sub-meter --root / token status 2>/dev/null | jq -r '.isolated // false' 2>/dev/null || printf 'false') == true ]]; then
      need_revocable=1
    fi
    if ((need_revocable)); then
      rev_url=$(jq -r '.revocable_cores.url // empty' "$WORK_DIR/manifest.json")
      rev_sha=$(jq -r '.revocable_cores.sha256 // empty' "$WORK_DIR/manifest.json")
      if [[ -z $rev_url || ! $rev_sha =~ ^[a-f0-9]{64}$ ]]; then
        echo "此发行包缺少可吊销内核工件，无法安全升级已安装的可吊销内核。" >&2
        exit 2
      fi
      curl --fail --location --silent --show-error "$rev_url" >"$WORK_DIR/revocable-cores.tar.gz"
      printf '%s  %s\n' "$rev_sha" "$WORK_DIR/revocable-cores.tar.gz" | sha256sum --check --status
      [[ $(tar -tzf "$WORK_DIR/revocable-cores.tar.gz" | LC_ALL=C sort) == $'sing-box\nxray' ]] || exit 2
      mkdir -p "$WORK_DIR/revocable"
      tar -xzf "$WORK_DIR/revocable-cores.tar.gz" -C "$WORK_DIR/revocable"
      for rev_core in xray sing-box; do
        check_release_binary_arch "$WORK_DIR/revocable/$rev_core" "$arch"
        chmod 0755 "$WORK_DIR/revocable/$rev_core"
      done
    fi
  fi
  STAGE_DIR="$WORK_DIR"
fi

buffer_deployment_output
if ((TEMPLATES_ONLY)); then
  if [[ ! -f $STAGE_DIR/scripts/sing-box-template.sh || ! -f $STAGE_DIR/templates/sing-box-1.15.jq ]]; then
    echo '此签名发行包不含版本化 sing-box 订阅模板。' >&2
    exit 2
  fi
  bash "$STAGE_DIR/scripts/cores.sh" template --templates-dir "$STAGE_DIR/templates"
  exit 0
fi

# Hold the same lock as apply, token updates and checkpoints throughout snapshot/restore.
if [[ $("$STAGE_DIR/vps-sub-meter" operation-lock-version) != 1 ]]; then
  echo "候选程序不支持升级操作锁，已中止升级。" >&2
  exit 2
fi
. "$STAGE_DIR/scripts/operation-lock.sh"
vsm_lock_operation / upgrade
if [[ -d "$ROLLBACK_DIR" ]]; then recover_saved_upgrade / "$ROLLBACK_DIR"; fi
"$STAGE_DIR/vps-sub-meter" recover
EXISTING_GEN=$(detect_local_generation)

# 1. Verify the backup and rollback snapshot before mutating project state
BACKUP="/root/pre-vsm-upgrade-$(date -u +%Y%m%dT%H%M%SZ).tar.gz"
if ! create_verified_backup "/" "$BACKUP"; then
  echo "升级前备份创建或校验失败，已中止升级（现网配置与服务未受影响）。" >&2
  exit 2
fi
[[ -f "$BACKUP" ]] && echo "已校验并创建升级前配置与账本备份: $BACKUP"
ROLLBACK_STAGE=$(mktemp -d /var/lib/vps-sub-meter/.upgrade-stage.XXXXXX)
if ! capture_upgrade_rollback / "$ROLLBACK_STAGE/rollback" "$EXISTING_GEN"; then
  echo "无法创建升级回滚快照，已中止升级。" >&2
  exit 2
fi
mv -T -- "$ROLLBACK_STAGE/rollback" "$ROLLBACK_DIR"
UPGRADE_ROLLBACK=1
sync -f "$ROLLBACK_DIR"

# 2. Install binaries, modular scripts & templates (preserving existing v2 user config/templates unless forced)
INSTALL_FLAGS=(--local-dir "$STAGE_DIR")
if [[ "$FORCE_TEMPLATES" -eq 1 ]]; then
  INSTALL_FLAGS+=(--force-templates)
fi
bash "$STAGE_DIR/scripts/install.sh" "${INSTALL_FLAGS[@]}"

# 3. Migrate legacy config/state first if needed, then ensure ONLY required cores
if [[ "$EXISTING_GEN" != "v2" ]]; then
  if ! command -v python3 >/dev/null 2>&1; then
    DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends python3 >/dev/null
  fi
  python3 /usr/local/lib/vps-sub-meter/migrate_legacy.py --root /
  /usr/local/bin/vsm status >/dev/null
fi

needed_cores=$(/usr/local/bin/vsm plan --json | jq -er '[.required_cores[] | select(.enabled and (.name == "xray" or .name == "sing-box")) | .name] | join(",")')
[[ -n "$needed_cores" ]] || needed_cores="none"
bash /usr/local/lib/vps-sub-meter/cores.sh ensure --cores "$needed_cores"
if [[ -e /etc/sysctl.d/99-vps-sub-meter.conf ]]; then
  bash /usr/local/lib/vps-sub-meter/net.sh tune-preview || true
fi

# 5. Reconcile certificates & cleanly retire Gen 1 / Gen 2 services before `vsm apply`
cert_plan=$(/usr/local/bin/vsm plan --json)
CERT_MODE=$(jq -er '.cert_source' <<<"$cert_plan")
DOMAIN_VAL=$(jq -r 'if .mode == "ip" then "" else .tls_sni end' <<<"$cert_plan")
LEGACY_CERT_MODE=""
if [[ -r /etc/sbctl/config.toml ]]; then
  LEGACY_CERT_MODE=$(awk -F'"' '/^certificate_mode[[:space:]]*=/{print $2; exit}' /etc/sbctl/config.toml || true)
fi

cert_pair_valid() {
  local sni=$1
  local dir="/var/lib/vps-sub-meter/certificates/${sni}"
  bash /usr/local/lib/vps-sub-meter/cert.sh validate-pair "$sni" "${dir}/fullchain.pem" "${dir}/privkey.pem"
}

import_legacy_sbctl_cert() {
  local sni=$1
  local src="/var/lib/sbctl/certificates/${sni}"
  local dst="/var/lib/vps-sub-meter/certificates/${sni}"
  [[ -d "$src" ]] || return 1
  local fc="" pk=""
  if [[ -r "${src}/fullchain.pem" && -r "${src}/privkey.pem" ]]; then
    fc="${src}/fullchain.pem"
    pk="${src}/privkey.pem"
  elif [[ -r "${src}/cert.pem" && -r "${src}/key.pem" ]]; then
    fc="${src}/cert.pem"
    pk="${src}/key.pem"
  else
    return 1
  fi
  getent group vsm-cert >/dev/null || groupadd --system vsm-cert
  mkdir -p "$dst"
  chown root:vsm-cert "$dst"
  chmod 0750 "$dst"
  install -m 0640 -o root -g vsm-cert -L "$fc" "${dst}/fullchain.pem" 2>/dev/null \
    || cat "$fc" > "${dst}/fullchain.pem"
  install -m 0640 -o root -g vsm-cert -L "$pk" "${dst}/privkey.pem" 2>/dev/null \
    || cat "$pk" > "${dst}/privkey.pem"
  chown root:vsm-cert "${dst}/fullchain.pem" "${dst}/privkey.pem"
  chmod 0640 "${dst}/fullchain.pem" "${dst}/privkey.pem"
}

: >"$ROLLBACK_DIR/touched-services"
sync -f "$ROLLBACK_DIR"
retire_unit() {
  systemctl disable --now "$1" 2>/dev/null || true
}

if [[ "$EXISTING_GEN" == "sbctl" ]]; then
  if [[ -n "$DOMAIN_VAL" && -r "/etc/letsencrypt/live/${DOMAIN_VAL}/fullchain.pem" ]]; then
    bash /usr/local/lib/vps-sub-meter/cert.sh sync "$DOMAIN_VAL" || true
  elif [[ -n "$DOMAIN_VAL" ]]; then
    import_legacy_sbctl_cert "$DOMAIN_VAL" || true
  elif [[ -d /var/lib/sbctl/certificates/www.bing.com ]]; then
    import_legacy_sbctl_cert "www.bing.com" || true
  fi
  bash /usr/local/lib/vps-sub-meter/migrate-sbctl.sh
elif [[ "$EXISTING_GEN" == "sub-srv-v1" ]]; then
  # Copy Caddy certificate if present before stopping Caddy
  if [[ -n "$DOMAIN_VAL" ]]; then
    caddy_crt=$(find /var/lib/caddy/.local/share/caddy/certificates -type f -name "${DOMAIN_VAL}.crt" 2>/dev/null | head -n1 || true)
    caddy_key=$(find /var/lib/caddy/.local/share/caddy/certificates -type f -name "${DOMAIN_VAL}.key" 2>/dev/null | head -n1 || true)
    if [[ -r "$caddy_crt" && -r "$caddy_key" ]]; then
      dest="/var/lib/vps-sub-meter/certificates/${DOMAIN_VAL}"
      mkdir -p "$dest"
      chown root:vsm-cert "$dest"
      chmod 0750 "$dest"
      install -m 0640 -o root -g vsm-cert "$caddy_crt" "${dest}/fullchain.pem"
      install -m 0640 -o root -g vsm-cert "$caddy_key" "${dest}/privkey.pem"
    fi
  fi
  for u in sub-server.service refresh-sub-copy.timer refresh-sub-copy.service \
           reset-tx-baseline.timer reset-tx-baseline.service \
           sync-caddy-cert-to-singbox.timer sync-caddy-cert-to-singbox.service \
           sb.service sing-box.service; do
    retire_unit "$u"
  done
  if caddy_is_shared /etc/caddy/Caddyfile "$DOMAIN_VAL"; then
    echo "注意: 检测到 /etc/caddy/Caddyfile 服务其他站点，已保留 caddy.service 运行（若端口冲突请调整配置或启用外部证书模式）。" >&2
  else
    retire_unit "caddy.service"
  fi
fi

if [[ "$CERT_MODE" == external-* ]]; then
  echo "外部证书将随配置事务校验并同步。"
elif [[ -z "$DOMAIN_VAL" ]]; then
  if ! cert_pair_valid "www.bing.com"; then
    rm -f /var/lib/vps-sub-meter/certificates/www.bing.com/{fullchain,privkey}.pem
    bash /usr/local/lib/vps-sub-meter/cert.sh self-signed "www.bing.com"
  fi
elif ! cert_pair_valid "$DOMAIN_VAL"; then
  rm -f "/var/lib/vps-sub-meter/certificates/${DOMAIN_VAL}/"{fullchain,privkey}.pem
  if [[ -r "/etc/letsencrypt/live/${DOMAIN_VAL}/fullchain.pem" && -r "/etc/letsencrypt/live/${DOMAIN_VAL}/privkey.pem" ]]; then
    bash /usr/local/lib/vps-sub-meter/cert.sh sync "$DOMAIN_VAL" || true
  elif [[ "$LEGACY_CERT_MODE" == "self-signed" ]]; then
    bash /usr/local/lib/vps-sub-meter/cert.sh self-signed "$DOMAIN_VAL"
  else
    acme_port=$(jq -er '.listeners[] | select(.purpose == "acme-http01") | .port' <<<"$cert_plan")
    bash /usr/local/lib/vps-sub-meter/net.sh acme-issue "$acme_port" "$DOMAIN_VAL"
  fi
fi

# Ensure certificate readability by vsm-cert group (xray / sing-box / vps-sub-meter)
chown -R root:vsm-cert /var/lib/vps-sub-meter/certificates
find /var/lib/vps-sub-meter/certificates -type d -exec chmod 0750 {} +
find /var/lib/vps-sub-meter/certificates -type f -exec chmod 0640 {} +

# 6. Apply and verify the new version. The EXIT trap restores the pre-upgrade state on failure.
apply_args=(apply)
if [[ "$EXISTING_GEN" == sbctl && -s /etc/cloudflared/sbctl-argo.token ]] \
   && /usr/local/bin/vsm config show | jq -e '.argo.enabled' >/dev/null; then
  apply_args+=(--argo-token-from /etc/cloudflared/sbctl-argo.token)
fi
: >"$ROLLBACK_DIR/firewall-phase"
sync -f "$ROLLBACK_DIR"
/usr/local/bin/vsm "${apply_args[@]}"
/usr/local/bin/vsm status
mv -T -- "$ROLLBACK_DIR" "$ROLLBACK_STAGE/committed"
UPGRADE_ROLLBACK=0
if [[ "$EXISTING_GEN" == sub-srv-v1 ]]; then
  echo "已为旧版订阅生成新令牌，请重新导入订阅。"
fi
echo "升级完成！可运行 \`vsm sub --qr\` 获取订阅，或运行 \`ly\` 打开交互菜单。"
}
