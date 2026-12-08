#!/usr/bin/env bash
set -euo pipefail

# Official core installer/updater with protocol-filtered selection,
# project-managed binary paths, external core reuse, and strict SHA-256 verification.

XRAY_VERSION="${XRAY_VERSION:-26.11.9}"
SING_BOX_VERSION="${SING_BOX_VERSION:-1.14.8}"
VSM_ROOT="${VSM_ROOT:-/}"

ACTION=""
CORES_ARG=""
MIGRATE_MANAGED=0
ALLOW_DOWNGRADE=0
USE_EXISTING=()
TEMPLATE_DIR=""

while [[ $# -gt 0 ]]; do
  case "$1" in
    ensure|update|template)
      ACTION="$1"
      shift
      ;;
    --root)
      VSM_ROOT=${2:?missing --root dir}
      shift 2
      ;;
    --cores)
      CORES_ARG=${2:?missing --cores list}
      shift 2
      ;;
    --use-existing)
      USE_EXISTING+=("${2:?missing core=path}")
      shift 2
      ;;
    --migrate-managed)
      MIGRATE_MANAGED=1
      shift
      ;;
    --allow-downgrade)
      ALLOW_DOWNGRADE=1
      shift
      ;;
    --templates-dir)
      TEMPLATE_DIR=${2:?missing templates dir}
      shift 2
      ;;
    -h|--help)
      echo "用法: $0 [ensure|update] [--cores xray,sing-box] [--use-existing core=/path] [--migrate-managed] [--root dir]"
      echo "      $0 update --allow-downgrade [--cores xray,sing-box]"
      echo "      $0 template [--templates-dir dir] [--root dir]"
      exit 0
      ;;
    *)
      echo "未知参数: $1" >&2
      exit 2
      ;;
  esac
done

[[ -n "$ACTION" ]] || ACTION="ensure"
if ((ALLOW_DOWNGRADE)) && [[ $ACTION != update ]]; then
  echo '--allow-downgrade 仅用于 update。' >&2
  exit 2
fi
if [[ $ACTION != template && -n $TEMPLATE_DIR ]]; then
  echo '--templates-dir 仅用于 template。' >&2
  exit 2
fi
if [[ $ACTION == template ]] && { [[ -n $CORES_ARG ]] || ((MIGRATE_MANAGED || ${#USE_EXISTING[@]})); }; then
  echo 'template 不能与内核安装选项一起使用。' >&2
  exit 2
fi

prefix="${VSM_ROOT%/}"
[[ "$VSM_ROOT" == "/" ]] && prefix=""
script_dir=$(dirname -- "${BASH_SOURCE[0]}")
. "$script_dir/core-paths.sh"
if [[ "$VSM_ROOT" == / ]]; then
  trap '' HUP
  . "$script_dir/operation-lock.sh"
  vsm_lock_operation "$VSM_ROOT"
fi

MANAGED_LIB="${prefix}/usr/local/lib/vps-sub-meter"
MANAGED_BIN_DIR="$MANAGED_LIB/bin"
MANAGED_XRAY_ASSET_DIR="$MANAGED_LIB/share/xray"
LEGACY_XRAY_ASSET_DIR="$prefix/usr/local/share/xray"
HOST_STATE="${prefix}/var/lib/vps-sub-meter/host-state.json"

case "$(uname -m)" in
  x86_64)  ARCH_SB="amd64"; ARCH_XRAY="64" ;;
  aarch64) ARCH_SB="arm64"; ARCH_XRAY="arm64-v8a" ;;
  *) echo "不支持的架构: $(uname -m)" >&2; exit 2 ;;
esac

at_least() {
  local current=${1%%+*} required=${2%%+*}
  [[ $current =~ ^[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z.-]+)?$ ]] || return 1
  dpkg --compare-versions "${current/-/~}" ge "${required/-/~}"
}

ensure_host_state() {
  mkdir -p "$(dirname "$HOST_STATE")"
  if [[ ! -f "$HOST_STATE" ]]; then
    cat >"$HOST_STATE" <<'EOF'
{
  "schema": 1,
  "accounts_created": [],
  "groups_created": [],
  "dirs_created": [],
  "units_managed": [],
  "cores": {},
  "ufw_rules": [],
  "sysctl": {
    "managed_file": null,
    "keys": {}
  }
}
EOF
    chmod 0640 "$HOST_STATE"
  fi
}

record_core_state() {
  local key=${1:?} ownership=${2:?} bin_path=${3:?} asset_dir=${4:-}
  command -v jq >/dev/null 2>&1 || return 0
  ensure_host_state
  local tmp
  tmp=$(mktemp "$(dirname "$HOST_STATE")/.host-state.XXXXXX")
  jq --arg k "$key" --arg own "$ownership" --arg bin "$bin_path" --arg asset "$asset_dir" \
    '.cores[$k] = (
      {ownership: $own, bin: $bin}
      + (if $asset != "" then {asset_dir: $asset} else {} end)
    )' "$HOST_STATE" >"$tmp"
  chmod 0640 "$tmp"
  mv -f "$tmp" "$HOST_STATE"
}

github_asset_sha256() {
  local repo=$1 tag=$2 asset=$3
  curl -fsSL --proto '=https' --retry 3 \
    -H "Accept: application/vnd.github+json" \
    "https://api.github.com/repos/${repo}/releases/tags/${tag}" \
    | jq -r --arg name "$asset" '.assets[] | select(.name == $name) | .digest // empty' \
    | sed -n 's/^sha256://p'
}

install_xray() (
  local work asset url expected data
  work=$(mktemp -d)
  trap 'rm -rf "$work"' EXIT
  asset="Xray-linux-${ARCH_XRAY}.zip"
  url="https://github.com/XTLS/Xray-core/releases/download/v${XRAY_VERSION}/${asset}"
  expected=$(github_asset_sha256 "XTLS/Xray-core" "v${XRAY_VERSION}" "$asset")
  if [[ -z "$expected" ]]; then
    curl -fsSL --proto '=https' --retry 3 -o "$work/${asset}.dgst" "${url}.dgst"
    expected=$(awk '/SHA2-256/{print $2; exit}' "$work/${asset}.dgst")
  fi
  [[ "$expected" =~ ^[0-9a-fA-F]{64}$ ]] || { echo "无法获取 Xray 官方 SHA-256 摘要，中止" >&2; exit 2; }
  echo "正在下载 Xray v${XRAY_VERSION} ..."
  curl -fsSL --proto '=https' --retry 3 -o "$work/$asset" "$url"
  printf '%s  %s\n' "$expected" "$work/$asset" | sha256sum --check --status
  unzip -p "$work/$asset" xray > "$work/xray"
  for data in geoip.dat geosite.dat; do
    unzip -p "$work/$asset" "$data" >"$work/$data"
  done
  install -m 0755 "$work/xray" "${MANAGED_BIN_DIR}/.xray.new"
  mv -fT -- "${MANAGED_BIN_DIR}/.xray.new" "${MANAGED_BIN_DIR}/xray"
  for data in geoip.dat geosite.dat; do
    install -m 0644 "$work/$data" "$MANAGED_XRAY_ASSET_DIR/.$data.new"
    mv -fT -- "$MANAGED_XRAY_ASSET_DIR/.$data.new" "$MANAGED_XRAY_ASSET_DIR/$data"
  done
  record_core_state "xray" "managed" "/usr/local/lib/vps-sub-meter/bin/xray" "/usr/local/lib/vps-sub-meter/share/xray"
  echo "Xray v${XRAY_VERSION} 安装完成 (${MANAGED_BIN_DIR}/xray)"
)

install_singbox() (
  local work asset url expected
  work=$(mktemp -d)
  trap 'rm -rf "$work"' EXIT
  asset="sing-box-${SING_BOX_VERSION}-linux-${ARCH_SB}.tar.gz"
  url="https://github.com/SagerNet/sing-box/releases/download/v${SING_BOX_VERSION}/${asset}"
  expected=$(github_asset_sha256 "SagerNet/sing-box" "v${SING_BOX_VERSION}" "$asset")
  [[ "$expected" =~ ^[0-9a-fA-F]{64}$ ]] || { echo "无法获取 sing-box 官方 SHA-256 摘要，中止" >&2; exit 2; }
  echo "正在下载 sing-box v${SING_BOX_VERSION} ..."
  curl -fsSL --proto '=https' --retry 3 -o "$work/$asset" "$url"
  printf '%s  %s\n' "$expected" "$work/$asset" | sha256sum --check --status
  tar -xzf "$work/$asset" -C "$work" "sing-box-${SING_BOX_VERSION}-linux-${ARCH_SB}/sing-box"
  install -m 0755 "$work/sing-box-${SING_BOX_VERSION}-linux-${ARCH_SB}/sing-box" "${MANAGED_BIN_DIR}/.sing-box.new"
  mv -fT -- "${MANAGED_BIN_DIR}/.sing-box.new" "${MANAGED_BIN_DIR}/sing-box"
  record_core_state "sing_box" "managed" "/usr/local/lib/vps-sub-meter/bin/sing-box" ""
  echo "sing-box v${SING_BOX_VERSION} 安装完成 (${MANAGED_BIN_DIR}/sing-box)"
)

record_existing_cores() {
  local spec core_name core_path check_path asset
  for spec in "${USE_EXISTING[@]}"; do
    core_name=${spec%%=*}
    core_path=${spec#*=}
    check_path="$core_path"
    [[ "$VSM_ROOT" != "/" ]] && check_path="${prefix}/${core_path#/}"
    [[ -x "$check_path" ]] || { echo "指定的外部内核不可执行: $core_path" >&2; exit 2; }
    case "$core_name" in
      xray)
        asset=""
        if [[ -d $LEGACY_XRAY_ASSET_DIR ]]; then
          asset="/usr/local/share/xray"
        fi
        record_core_state "xray" "external" "$core_path" "$asset"
        echo "已登记复用外部 xray 内核: $core_path"
        ;;
      sing-box|sing_box)
        record_core_state "sing_box" "external" "$core_path" ""
        echo "已登记复用外部 sing-box 内核: $core_path"
        ;;
      cloudflared)
        record_core_state "cloudflared" "external" "$core_path" ""
        echo "已登记复用外部 cloudflared: $core_path"
        ;;
      *)
        echo "不支持的内核名称: $core_name" >&2
        exit 2
        ;;
    esac
  done
}

can_migrate_xray() {
  [[ -x $prefix/usr/local/bin/xray && ! -e $MANAGED_BIN_DIR/xray && ! -L $MANAGED_BIN_DIR/xray ]]
}

migrate_managed_cores() {
  if can_migrate_xray; then
    install -m 0755 "${prefix}/usr/local/bin/xray" "${MANAGED_BIN_DIR}/xray"
    if [[ -d $LEGACY_XRAY_ASSET_DIR ]]; then
      cp -rn -- "$LEGACY_XRAY_ASSET_DIR/." "$MANAGED_XRAY_ASSET_DIR/"
    fi
    local data
    for data in geoip.dat geosite.dat; do
      if [[ -f $MANAGED_XRAY_ASSET_DIR/$data && ! -L $MANAGED_XRAY_ASSET_DIR/$data ]]; then
        chmod 0644 -- "$MANAGED_XRAY_ASSET_DIR/$data"
      fi
    done
    record_core_state "xray" "managed" "/usr/local/lib/vps-sub-meter/bin/xray" "/usr/local/lib/vps-sub-meter/share/xray"
    echo "已将 xray 迁入项目受管目录: ${MANAGED_BIN_DIR}/xray"
  fi
  if [[ -x "${prefix}/usr/local/bin/sing-box" && ! -e "${MANAGED_BIN_DIR}/sing-box" ]]; then
    install -m 0755 "${prefix}/usr/local/bin/sing-box" "${MANAGED_BIN_DIR}/sing-box"
    record_core_state "sing_box" "managed" "/usr/local/lib/vps-sub-meter/bin/sing-box" ""
    echo "已将 sing-box 迁入项目受管目录: ${MANAGED_BIN_DIR}/sing-box"
  fi
}

# Determine which cores to ensure/update
NEED_XRAY=0
NEED_SB=0
if [[ -n "$CORES_ARG" ]]; then
  IFS=',' read -r -a requested <<<"$CORES_ARG"
  for c in "${requested[@]}"; do
    c=${c#"${c%%[![:space:]]*}"}
    c=${c%"${c##*[![:space:]]}"}
    case "$c" in
      xray) NEED_XRAY=1 ;;
      sing-box|sing_box) NEED_SB=1 ;;
      none) ;;
      "") ;;
      *) echo "未知内核选项: $c" >&2; exit 2 ;;
    esac
  done
elif [[ -f "${prefix}/etc/vps-sub-meter/config.toml" && -x "${prefix}/usr/local/bin/vps-sub-meter" ]] && command -v jq >/dev/null 2>&1; then
  plan_json=$("${prefix}/usr/local/bin/vps-sub-meter" --root "$VSM_ROOT" plan --json 2>/dev/null || true)
  if [[ -n "$plan_json" ]]; then
    jq -e '.required_cores[] | select(.name == "xray" and .enabled == true)' >/dev/null 2>&1 <<<"$plan_json" && NEED_XRAY=1
    jq -e '.required_cores[] | select(.name == "sing-box" and .enabled == true)' >/dev/null 2>&1 <<<"$plan_json" && NEED_SB=1
  else
    NEED_XRAY=1
    NEED_SB=1
  fi
else
  NEED_XRAY=1
  NEED_SB=1
fi

defaults_dir="$MANAGED_LIB/defaults"
if [[ $ACTION == template ]]; then
  if [[ $VSM_ROOT == / && $(/usr/local/bin/vps-sub-meter operation-lock-version 2>/dev/null) != 1 ]]; then
    echo '当前 vps-sub-meter 不支持发布模板所需的操作锁。' >&2
    exit 2
  fi
  sb_path=$(vsm_installed_core "$VSM_ROOT" sing-box || true)
  cur_sb=$(vsm_core_version sing-box "$sb_path" 2>/dev/null || true)
  . "$script_dir/sing-box-template.sh"
  sync_singbox_template "$VSM_ROOT" "$sb_path" "$cur_sb" "${TEMPLATE_DIR:-$defaults_dir}" 1
  exit 0
fi

guard_downgrade() {
  local name=$1 target=$2 unit=$3 path current
  local -a paths=()
  if path=$(vsm_installed_core "$VSM_ROOT" "$name"); then paths+=("$path"); fi
  if [[ $VSM_ROOT == / ]] && path=$(vsm_running_bin "$unit"); then paths+=("$path"); fi
  for path in "${paths[@]}"; do
    current=$(vsm_core_version "$name" "$path" 2>/dev/null) || current=''
    if [[ -n $current ]] && ! at_least "$target" "$current"; then
      printf '%s 当前版本 %s 高于目标版本 %s。确需降级请显式使用 --allow-downgrade。\n' \
        "$name" "$current" "$target" >&2
      return 2
    fi
  done
}

if [[ $ACTION == update ]] && ((!ALLOW_DOWNGRADE)); then
  if ((NEED_XRAY)); then guard_downgrade xray "$XRAY_VERSION" vps-sub-meter-xray.service; fi
  if ((NEED_SB)); then guard_downgrade sing-box "$SING_BOX_VERSION" vps-sub-meter-singbox.service; fi
fi

if ((NEED_XRAY || NEED_SB || MIGRATE_MANAGED)); then
  vsm_public_dir "$VSM_ROOT" "$MANAGED_LIB"
  vsm_public_dir "$VSM_ROOT" "$MANAGED_BIN_DIR"
fi
if ((NEED_XRAY || MIGRATE_MANAGED)); then
  vsm_public_dir "$VSM_ROOT" "$MANAGED_LIB/share"
  vsm_public_dir "$VSM_ROOT" "$MANAGED_XRAY_ASSET_DIR"
  for data in geoip.dat geosite.dat; do
    if [[ -f $MANAGED_XRAY_ASSET_DIR/$data && ! -L $MANAGED_XRAY_ASSET_DIR/$data ]]; then
      chmod 0644 -- "$MANAGED_XRAY_ASSET_DIR/$data"
    fi
  done
fi
if [[ -d $LEGACY_XRAY_ASSET_DIR && ! -L $LEGACY_XRAY_ASSET_DIR ]]; then
  vsm_public_dir "$VSM_ROOT" "$LEGACY_XRAY_ASSET_DIR"
fi

if [[ $ACTION == update ]] && ((NEED_XRAY || NEED_SB || MIGRATE_MANAGED || ${#USE_EXISTING[@]})); then
  mkdir -p -- "$(dirname -- "$HOST_STATE")"
  component_units=()
  if [[ $VSM_ROOT == / && -f $prefix/etc/vps-sub-meter/config.toml ]]; then
    /usr/local/bin/vps-sub-meter recover >/dev/null
    if ((NEED_XRAY || MIGRATE_MANAGED)); then component_units+=(vps-sub-meter-xray.service); fi
    if ((NEED_SB || MIGRATE_MANAGED)); then component_units+=(vps-sub-meter-singbox.service); fi
  fi
  paths=("$HOST_STATE")
  if ((NEED_XRAY || MIGRATE_MANAGED)); then
    paths+=("$MANAGED_BIN_DIR/xray" "$MANAGED_XRAY_ASSET_DIR/"{geoip,geosite}.dat)
  fi
  if ((MIGRATE_MANAGED)) && can_migrate_xray && [[ -d $LEGACY_XRAY_ASSET_DIR ]]; then
    # Track paths that the no-clobber copy can create. Remove children before parents on rollback.
    while IFS= read -r -d '' source; do
      relative=${source#"$LEGACY_XRAY_ASSET_DIR"/}
      case $relative in geoip.dat|geosite.dat) continue ;; esac
      target="$MANAGED_XRAY_ASSET_DIR/$relative"
      if [[ ! -e $target && ! -L $target ]]; then paths+=("$target"); fi
    done < <(find -H "$LEGACY_XRAY_ASSET_DIR" -depth -mindepth 1 -print0)
  fi
  if ((NEED_SB || MIGRATE_MANAGED)); then paths+=("$MANAGED_BIN_DIR/sing-box"); fi
  if ((NEED_SB)); then paths+=("$prefix/etc/vps-sub-meter/templates/"{sing-box.json,.sing-box-managed.sha256}); fi
  vsm_snapshot_components "$VSM_ROOT" "${paths[@]}"
fi

record_existing_cores
if ((MIGRATE_MANAGED)); then migrate_managed_cores; fi

xray_path=$(vsm_installed_core "$VSM_ROOT" xray || true)
sb_path=$(vsm_installed_core "$VSM_ROOT" sing-box || true)
cur_xray=$(vsm_core_version xray "$xray_path" 2>/dev/null || true)
cur_sb=$(vsm_core_version sing-box "$sb_path" 2>/dev/null || true)
if ((NEED_XRAY)) && { [[ $ACTION == update ]] || ! at_least "${cur_xray:-0.0.0}" "$XRAY_VERSION"; }; then
  install_xray
fi

if ((NEED_SB)) && { [[ $ACTION == update ]] || ! at_least "${cur_sb:-0.0.0}" "$SING_BOX_VERSION"; }; then
  install_singbox
  sb_path="$MANAGED_BIN_DIR/sing-box"
  cur_sb="$SING_BOX_VERSION"
fi

if ((NEED_SB)) && [[ -s $defaults_dir/sing-box-1.15.jq && -f $script_dir/sing-box-template.sh ]]; then
  . "$script_dir/sing-box-template.sh"
  sync_singbox_template "$VSM_ROOT" "$sb_path" "$cur_sb" "$defaults_dir" 0
fi

if [[ $ACTION == update && -n ${component_snapshot:-} ]]; then
  if [[ $VSM_ROOT == / && -f $prefix/etc/vps-sub-meter/config.toml ]]; then
    vsm_apply_component_update
  fi
  component_committed=1
fi
