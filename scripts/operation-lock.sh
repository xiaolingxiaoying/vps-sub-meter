#!/usr/bin/env bash
# Share the Rust flock across a privileged shell operation and its children.
vsm_lock_operation() {
  local prefix=${1%/} pending=${2-} state lock fd expected actual
  state="$prefix/var/lib/vps-sub-meter"
  lock="$state/.operation.lock"
  if [[ ! -e "$state" ]]; then (umask 022; mkdir -p -- "$state") || return; fi
  if [[ -L "$state" || ! -d "$state" || $(stat -c %u -- "$state") != 0 || $((8#$(stat -c %a -- "$state") & 022)) != 0 || -L "$lock" ]]; then
    echo "操作锁所在目录不安全。" >&2
    return 2
  fi
  if [[ ! -e "$lock" ]]; then
    (umask 077; set -o noclobber; : >"$lock") || [[ -f "$lock" ]] || return
  fi
  if [[ -L "$lock" || ! -f "$lock" || $(stat -c %h -- "$lock") != 1 ]]; then
    echo "操作锁必须是普通文件。" >&2
    return 2
  fi
  if [[ -n ${VSM_OPERATION_LOCK_FD:-} ]]; then
    fd=$VSM_OPERATION_LOCK_FD
    [[ $fd =~ ^[0-9]+$ ]] || return 2
    expected=$(stat -Lc '%d:%i' -- "$lock") || return
    actual=$(stat -Lc '%d:%i' -- "/proc/$$/fd/$fd") || return
    [[ $expected == "$actual" ]] && flock -nx "$fd"
    return
  fi
  exec {fd}<>"$lock" || return
  flock -x "$fd" || return
  if [[ -e "$state/.upgrade-rollback" && "$pending" != upgrade ]]; then
    echo '程序升级等待恢复，请先运行 upgrade.sh --recover。' >&2
    return 2
  fi
  export VSM_OPERATION_LOCK_FD=$fd
}
