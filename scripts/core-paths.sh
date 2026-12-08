#!/usr/bin/env bash
# Shared by the component installers and version displays.

vsm_running_bin() {
  local pid
  pid=$(systemctl show -p MainPID --value "$1" 2>/dev/null) || return
  [[ $pid =~ ^[1-9][0-9]*$ && -x /proc/$pid/exe ]] || return 1
  printf '/proc/%s/exe' "$pid"
}

vsm_core_version() {
  local name=$1 bin=$2
  case $name in
    xray) "$bin" version | awk 'NR==1{print $2}' ;;
    sing-box) "$bin" version | awk 'NR==1{print $3}' ;;
    cloudflared) "$bin" --version | awk 'NR==1 && $3 ~ /^v?[0-9]+\.[0-9]+\.[0-9]+([-+][0-9A-Za-z.]+)?$/{print $3}' ;;
  esac
}

vsm_installed_core() {
  local prefix=${1%/} name=$2 key=${2//-/_} recorded path
  if [[ -r $prefix/var/lib/vps-sub-meter/host-state.json ]]; then
    recorded=$(jq -r --arg key "$key" '.cores[$key].bin // empty' \
      "$prefix/var/lib/vps-sub-meter/host-state.json" 2>/dev/null) || recorded=''
    if [[ $recorded == /* && -x $prefix$recorded ]]; then
      printf '%s' "$prefix$recorded"
      return
    fi
  fi
  for path in "$prefix/usr/local/lib/vps-sub-meter/bin/$name" "$prefix/usr/local/bin/$name"; do
    if [[ -x $path ]]; then printf '%s' "$path"; return; fi
  done
  return 1
}

vsm_version_label() {
  local name=$1 unit=$2 installed=$3 running current pending=''
  if running=$(vsm_running_bin "$unit"); then
    current=$(vsm_core_version "$name" "$running" 2>/dev/null) || current=''
    printf '%s' "${current:-未知}"
    if [[ -n $installed && ! $running -ef $installed ]]; then
      pending=$(vsm_core_version "$name" "$installed" 2>/dev/null) || pending=''
      printf ' → 待切换 %s' "${pending:-未知}"
    fi
  elif [[ -n $installed ]]; then
    pending=$(vsm_core_version "$name" "$installed" 2>/dev/null) || pending=''
    printf '%s' "${pending:-未知}"
  else
    printf '未安装'
  fi
}

vsm_public_dir() {
  local root=$1 dir=$2
  if [[ -L $dir ]]; then
    printf '运行目录必须是普通目录: %s\n' "$dir" >&2
    return 2
  fi
  mkdir -p -- "$dir" || return
  if [[ $root == / ]]; then chown root:root -- "$dir" || return; fi
  chmod 0755 -- "$dir"
}

# Hold the deployment lock across this snapshot, apply, and any rollback.
vsm_snapshot_components() {
  component_root=$1
  shift
  component_paths=("$@")
  component_snapshot=$(mktemp -d "${component_root%/}/var/lib/vps-sub-meter/.component-update.XXXXXX")
  component_committed=0
  component_ready=0
  component_applied=0
  trap 'vsm_finish_component_update "$?"' EXIT
  trap 'exit 130' INT
  trap 'exit 143' TERM

  local i file
  for i in "${!component_paths[@]}"; do
    file=${component_paths[i]}
    if [[ -e $file || -L $file ]]; then
      cp -aT --reflink=auto -- "$file" "$component_snapshot/$i"
    fi
  done
  component_previous=()
  local unit bin
  for unit in "${component_units[@]}"; do
    if bin=$(vsm_running_bin "$unit"); then
      component_previous+=("$(stat -Lc '%d:%i' -- "$bin" 2>/dev/null || true)")
    else
      component_previous+=('')
    fi
  done
  component_ready=1
}

vsm_apply_component_update() {
  local vsm="${component_root%/}/usr/local/bin/vps-sub-meter" rc=0
  component_applied=1
  "$vsm" --root "$component_root" apply >"$component_snapshot/apply.log" 2>&1 || rc=$?
  if ((rc == 0)); then component_committed=1; fi
  cat "$component_snapshot/apply.log" || true
  return "$rc"
}

vsm_finish_component_update() {
  local rc=$1 failed=0 i file candidate bin unit
  trap - EXIT
  trap '' INT TERM
  if ((rc && component_ready && !component_committed)); then
    for i in "${!component_paths[@]}"; do
      file=${component_paths[i]}
      if [[ ! -e $component_snapshot/$i && ! -L $component_snapshot/$i ]]; then
        if [[ -d $file && ! -L $file ]]; then
          rmdir -- "$file" || failed=1
        else
          rm -f -- "$file" || failed=1
        fi
        continue
      fi
      if [[ -f $file && ! -L $file && ! -L $component_snapshot/$i ]] &&
        [[ $(stat -c '%a:%u:%g' -- "$file") == "$(stat -c '%a:%u:%g' -- "$component_snapshot/$i")" ]] &&
        cmp -s -- "$component_snapshot/$i" "$file"; then
        continue
      fi
      candidate=$(mktemp -- "$file.rollback.XXXXXX") || { failed=1; continue; }
      if ! cp -aT -- "$component_snapshot/$i" "$candidate" || ! mv -fT -- "$candidate" "$file"; then
        rm -f -- "$candidate"
        failed=1
      fi
    done
    if ((component_applied && !failed)); then
      {
        if "${component_root%/}/usr/local/bin/vps-sub-meter" --root "$component_root" recover; then
          for i in "${!component_units[@]}"; do
            [[ -n ${component_previous[i]} ]] || continue
            unit=${component_units[i]}
            if bin=$(vsm_running_bin "$unit") &&
              [[ $(stat -Lc '%d:%i' -- "$bin" 2>/dev/null || true) == "${component_previous[i]}" ]]; then
              continue
            fi
            systemctl restart "$unit" && systemctl is-active --quiet "$unit" || failed=1
          done
        else
          failed=1
        fi
      } >"$component_snapshot/recover.log" 2>&1
      cat "$component_snapshot/recover.log" || true
    fi
  fi
  if ((failed)); then
    printf '组件回滚未完成，已保留快照: %s\n' "$component_snapshot" >&2
    exit 2
  fi
  rm -rf -- "$component_snapshot"
  exit "$rc"
}
