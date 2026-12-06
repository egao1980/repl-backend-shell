# repl-backend-shell: session helper, bash part (3.2 and newer).
# Sourced by __rbs_init when the session shell is bash.

__rbs_bash=1
__rbs_shell=$BASH
shopt -s expand_aliases
# POSIX mode may end the shell on a syntax error in a sourced file: check first.
shopt -qo posix || __rbs_check=
# file name without its directory: bash 3.2 cuts a long PS4 short
__rbs_ps4="+$__rbs_tag:\${BASH_SOURCE+\${BASH_SOURCE##*/}}:\${LINENO}:\${FUNCNAME[0]-}: "
__rbs_xfd=
__rbs_traced=

__rbs_info_more() {
  command printf 'bash=%s\nmajor=%s\nminor=%s\n' "$BASH_VERSION" "${BASH_VERSINFO[0]}" "${BASH_VERSINFO[1]}"
  ! shopt -qo posix || command printf 'posix=1\n'
}

__rbs_jobsp() { jobs -pr; }

# Interrupt: SIGINT sets a DEBUG trap that returns 2 (extdebug: "return from
# the current function or sourced file") before every command, so the running
# code unwinds frame by frame up to the request line.
__rbs_unwind() {
  local frame
  # user code runs inside the request's `.`: unwind while such a frame is left
  for frame in "${FUNCNAME[@]}"; do
    [ "$frame" != source ] || return 2
  done
  return 0
}

# The DEBUG trap is set in the trap string: one set inside a function is
# dropped when the function returns.
__rbs_int() {
  __rbs_intr=1
  __rbs_xd=1
  shopt -q extdebug || __rbs_xd=
  shopt -s extdebug
}

__rbs_arm() {
  trap '[ -z "${__rbs_running-}" ] || [ -n "${__rbs_intr-}" ] || {
    __rbs_dbg=$(trap -p DEBUG)
    __rbs_int
    trap __rbs_unwind DEBUG
  }' INT
}

__rbs_unwound() {
  [ -n "$__rbs_xd" ] || shopt -u extdebug
  __rbs_fin="trap - DEBUG; $__rbs_dbg"
}

# The directory stack is part of the context.
__rbs_ctx_save() {
  __rbs_ctx_pwd=$PWD __rbs_ctx_old=${OLDPWD-}
  __rbs_ctx_stack=("${DIRSTACK[@]}")
}

__rbs_ctx_restore() {
  local i
  CDPATH= builtin cd -- "$__rbs_ctx_pwd" 2>/dev/null
  OLDPWD=$__rbs_ctx_old
  builtin dirs -c
  for ((i = ${#__rbs_ctx_stack[@]} - 1; i >= 1; i--)); do
    builtin pushd -n -- "${__rbs_ctx_stack[i]}" >/dev/null 2>&1
  done
}

__rbs_syntax() {
  if shopt -q extglob; then "$__rbs_shell" -O extglob -n "$1"; else "$__rbs_shell" -n "$1"; fi
}

__rbs_describe() {
  local found=1
  if type -a -- "$1" 2>/dev/null; then found=0; fi
  if declare -p -- "$1" 2>/dev/null; then found=0; fi
  return $found
}

__rbs_doc() { help -- "$1" 2>/dev/null; }

__rbs_arglist() {
  case $(type -t -- "$1") in
    builtin | keyword) help -s -- "$1" 2>/dev/null ;;
    function) command printf '%s "$@"\n' "$1" ;;
    *) return 1 ;;
  esac
}

__rbs_complete() {
  case $1 in
    \$*) compgen -v -P '$' -- "${1#\$}" ;;
    */* | \~* | .*) compgen -f -- "$1" ;;
    *) compgen -c -- "$1" ;;
  esac | LC_ALL=C command sort -u
}

__rbs_apropos() {
  {
    compgen -c
    compgen -v
  } | command grep -i -F -e "$1" | LC_ALL=C command sort -u
}

# Lines "KIND<TAB>DATA": function LINE FILE, alias, builtin, keyword, file PATH.
__rbs_whereis() {
  local loc
  loc=$(
    shopt -s extdebug
    declare -F -- "$1"
  )
  [ -z "$loc" ] || command printf 'function\t%s\n' "${loc#* }"
  case $(type -t -- "$1") in
    alias | builtin | keyword) command printf '%s\t\n' "$(type -t -- "$1")" ;;
  esac
  type -aP -- "$1" 2>/dev/null | while IFS= read -r loc; do
    command printf 'file\t%s\n' "$loc"
  done
  return 0
}

# NUL-separated: attributes, then the value, or KEY VALUE pairs of an array.
__rbs_inspect() {
  local __rbs_d __rbs_k
  __rbs_d=$(declare -p -- "$1" 2>/dev/null) || return 1
  __rbs_d=${__rbs_d#declare }
  __rbs_d=${__rbs_d%% *}
  command printf '%s\0' "$__rbs_d"
  case $__rbs_d in
    *[aA]*) eval 'for __rbs_k in "${!'"$1"'[@]}"; do
                    command printf "%s\0%s\0" "$__rbs_k" "${'"$1"'[$__rbs_k]}"
                  done' ;;
    *) command printf '%s\0' "${!1}" ;;
  esac
}

__rbs_jobs() { jobs -l; }
__rbs_kill() { kill "%$1"; }

# __rbs_expand ID FIRST-WORD VARIABLE...: the words of the simple command in
# ID.code after expansion. Runs in a subshell: nothing it assigns reaches the
# session. Each VARIABLE is used in $((...)) and must hold a plain number:
# arithmetic evaluates any other value as an expression.
__rbs_expand() {
  (
    set +e +u
    __rbs_t=$(<"$__rbs_dir/$1.code") || exit 1
    __rbs_w=$2
    shift 2
    for __rbs_v in "$@"; do
      __rbs_a=${!__rbs_v:-0}
      case ${__rbs_a#-} in
        '' | *[!0-9]*)
          command printf '%s does not hold a plain number: $((...)) would evaluate its value as an expression\n' "$__rbs_v" >&2
          exit 3
          ;;
      esac
    done
    set -- x "$__rbs_w"
    if [ -n "$2" ] && __rbs_a=$(alias -- "$2" 2>/dev/null); then
      __rbs_a=${__rbs_a#*=}
      eval "__rbs_a=$__rbs_a"
      __rbs_t=${__rbs_t#"$2"}
      eval "set -- $__rbs_t" || exit 1
      command printf '%s' "$__rbs_a"
    else
      eval "set -- $__rbs_t" || exit 1
      [ $# -eq 0 ] || command printf '%q' "$1"
      [ $# -eq 0 ] || shift
    fi
    [ $# -eq 0 ] || command printf ' %q' "$@"
    command printf '\n'
  )
}

# Function trace: NAME becomes a wrapper around a copy of its body. Entries go
# to the session's trace file: "> NAME ARG..." and "< NAME = STATUS".
__rbs_tr_enter() {
  local name=$1
  shift
  {
    command printf '> %s' "$name"
    [ $# -eq 0 ] || command printf ' %q' "$@"
    command printf '\n'
  } >>"$__rbs_dir/trace"
}

__rbs_tr_exit() {
  command printf '< %s = %s\n' "$1" "$2" >>"$__rbs_dir/trace"
  return "$2"
}

__rbs_trace_on() {
  local body
  if ! declare -F -- "$1" >/dev/null; then
    command printf '%s: not a function\n' "$1" >&2
    return 1
  fi
  case " $__rbs_traced " in *" $1 "*) return 0 ;; esac
  body=$(declare -f -- "$1")
  eval "__rbs_orig_$1 () ${body#*$'\n'}" || return 1
  eval "$1 () { __rbs_tr_enter $1 \"\$@\"; __rbs_orig_$1 \"\$@\"; __rbs_tr_exit $1 \$?; }" || return 1
  __rbs_traced="$__rbs_traced $1"
}

__rbs_trace_off() {
  local body name rest=
  case " $__rbs_traced " in *" $1 "*) ;; *) return 0 ;; esac
  body=$(declare -f -- "$1")
  # a function redefined while traced keeps its new body
  case $body in
    *"__rbs_orig_$1 "*)
      body=$(declare -f -- "__rbs_orig_$1")
      eval "$1 () ${body#*$'\n'}"
      ;;
  esac
  unset -f "__rbs_orig_$1"
  for name in $__rbs_traced; do
    [ "$name" = "$1" ] || rest="$rest $name"
  done
  __rbs_traced=$rest
}

__rbs_trace_off_all() {
  local name
  for name in $__rbs_traced; do __rbs_trace_off "$name"; done
  __rbs_xtrace_off
}

# bash 4.1+: xtrace has its own descriptor, appended to the trace file.
__rbs_xtrace_on() {
  [ -n "$__rbs_xtrace" ] || __rbs_ps4_user=${PS4-}
  PS4=$__rbs_ps4
  __rbs_xtrace=1
  if [ -z "$__rbs_xfd" ] && __rbs_has_xfd; then
    exec {__rbs_xfd}>>"$__rbs_dir/trace"
    BASH_XTRACEFD=$__rbs_xfd
  fi
}

__rbs_xtrace_off() {
  [ -z "$__rbs_xtrace" ] || PS4=$__rbs_ps4_user
  __rbs_xtrace=
  case $__rbs_opts in *x*) __rbs_opts=${__rbs_opts%%x*}${__rbs_opts#*x} ;; esac
  if [ -n "$__rbs_xfd" ]; then
    unset BASH_XTRACEFD
    eval "exec $__rbs_xfd>&-" 2>/dev/null
    __rbs_xfd=
  fi
}

__rbs_has_xfd() {
  [ "${BASH_VERSINFO[0]}" -gt 4 ] || { [ "${BASH_VERSINFO[0]}" -eq 4 ] && [ "${BASH_VERSINFO[1]}" -ge 1 ]; }
}
