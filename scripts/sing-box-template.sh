#!/usr/bin/env bash

# Called under the deployment lock. The Rust renderer reads the active JSON file.
sync_singbox_template() (
  local prefix=${1%/} core_bin=$2 version=$3 source=$4 publish=$5
  local defaults="$prefix/usr/local/lib/vps-sub-meter/defaults"
  local templates="$prefix/etc/vps-sub-meter/templates"
  local active="$templates/sing-box.json"
  local managed="$templates/.sing-box-managed.sha256"
  local version_pin="$templates/sing-box-client-version"
  local vsm="$prefix/usr/local/bin/vps-sub-meter"
  local work profile=1.14 minor prior_hash='' next_hash changed=0 custom=0 name
  local -a files=(sing-box.json sing-box-1.15.jq)

  if [[ -e $version_pin || -L $version_pin ]]; then
    if [[ ! -f $version_pin || -L $version_pin ]]; then
      echo 'sing-box-client-version 必须是普通文件。' >&2
      return 2
    fi
    version=$(<"$version_pin")
    version=${version%$'\r'}
  fi
  version=${version:-1.14}
  if [[ ! $version =~ ^1\.(0|[1-9][0-9]{0,3})(\.[0-9]+([-+][0-9A-Za-z.+-]+)?)?$ ]]; then
    printf '无法为 sing-box 版本 %s 选择订阅模板。\n' "$version" >&2
    return 2
  fi
  minor=${BASH_REMATCH[1]}
  if ((minor < 14)); then
    printf 'sing-box 订阅模板要求 1.14 或更新版本，当前为 %s。\n' "$version" >&2
    return 2
  fi
  if ((minor >= 15)); then profile=1.15; fi

  for name in "${files[@]}"; do
    if [[ ! -s $source/$name || -L $source/$name || ! -f $source/$name ]]; then
      printf '缺少有效的 sing-box 模板文件 %s。\n' "$source/$name" >&2
      return 2
    fi
  done

  if [[ -L $templates || -L $defaults ]]; then
    echo '模板目录必须是普通目录。' >&2
    return 2
  fi
  mkdir -p -- "$templates" "$defaults"
  work=$(mktemp -d "$templates/.sing-box-template.XXXXXX")
  trap 'rm -rf -- "$work"' EXIT
  if [[ $profile == 1.15 ]]; then
    jq -f "$source/sing-box-1.15.jq" "$source/sing-box.json" >"$work/candidate"
  else
    cp -- "$source/sing-box.json" "$work/candidate"
  fi
  jq -e -s 'length == 1 and (.[0] | type == "object" and (.inbounds | type == "array") and (.route | type == "object"))' \
    "$work/candidate" >/dev/null

  if [[ -e $active || -L $active ]]; then
    if [[ ! -f $active || -L $active ]]; then
      custom=1
    else
      prior_hash=$(sha256sum <"$active")
      prior_hash=${prior_hash%% *}
      if ! cmp -s "$active" "$defaults/sing-box.json" \
        && ! { [[ -f $managed && ! -L $managed ]] && grep -Fxq -- "$prior_hash" "$managed"; }; then
        custom=1
      fi
    fi
  fi

  if ((custom)); then
    echo '已保留自定义 sing-box 订阅模板。'
  elif ! cmp -s "$work/candidate" "$active"; then
    if [[ -n $core_bin ]]; then
      # The renderer fills the empty URLTest group when publishing subscriptions.
      jq '(.outbounds[] | select(.type == "urltest" and .outbounds == []).outbounds) = ["DIRECT"]' \
        "$work/candidate" >"$work/check.json"
      "$core_bin" check -D "$work" -c "$work/check.json"
    fi
    if [[ -n $prior_hash ]]; then cp -p -- "$active" "$work/previous"; fi
    next_hash=$(sha256sum <"$work/candidate")
    next_hash=${next_hash%% *}
    # Record both hashes before switching so an interrupted update can be retried.
    printf '%s\n%s\n' "$next_hash" "$prior_hash" >"$work/managed"
    mv -fT -- "$work/managed" "$managed"
    chmod 0644 "$work/candidate"
    mv -fT -- "$work/candidate" "$active"
    changed=1
  fi

  if ((publish && !custom)) && [[ -f $prefix/etc/vps-sub-meter/config.toml ]]; then
    local rc=0
    "$vsm" --root "$1" apply || rc=$?
    if ((rc)); then
      if ((changed)); then
        if [[ -f $work/previous ]]; then
          mv -fT -- "$work/previous" "$active"
        else
          rm -f -- "$active"
        fi
      fi
      return "$rc"
    fi
  fi

  if [[ $source != "$defaults" ]]; then
    for name in "${files[@]}"; do
      install -m 0644 -- "$source/$name" "$defaults/.$name.new"
      mv -fT -- "$defaults/.$name.new" "$defaults/$name"
    done
  fi
  if ((!custom)); then
    printf 'sing-box %s 订阅模板已就绪（目标版本 %s）。\n' "$profile" "$version"
  fi
)
