# repl-backend-shell: session helper, bash part (3.2 and newer).
# Sourced by __rbs_init when the session shell is bash.

__rbs_bash=1
__rbs_shell=$BASH
builtin shopt -s expand_aliases
# Helpers call builtins through `builtin` and programs through `command`: a
# session function or alias of the same name does not run. `builtin` and
# `command` themselves are trusted. The DEBUG and ERR traps of the session are
# stashed after each request (top level: a trap changed in a function comes
# back on return) and put back before the next user code. The strings are
# evaluated where aliases are on: their words are quoted.
__rbs_save='__rbs_tdbg=$(\builtin trap -p DEBUG) __rbs_terr=$(\builtin trap -p ERR); \builtin trap - DEBUG ERR'
__rbs_load='\builtin eval "${__rbs_terr:+\\builtin $__rbs_terr}"; \builtin eval "${__rbs_tdbg:+\\builtin $__rbs_tdbg}"'
# POSIX mode may end the shell on a syntax error in a sourced file: check first.
builtin shopt -qo posix || __rbs_check=
# file name without its directory: bash 3.2 cuts a long PS4 short
__rbs_ps4="+$__rbs_tag:\${BASH_SOURCE+\${BASH_SOURCE##*/}}:\${LINENO}:\${FUNCNAME[0]-}: "
__rbs_xfd=
__rbs_traced=

__rbs_info_more() {
  command printf 'bash=%s\nmajor=%s\nminor=%s\n' "$BASH_VERSION" "${BASH_VERSINFO[0]}" "${BASH_VERSINFO[1]}"
  ! builtin shopt -qo posix || command printf 'posix=1\n'
}

__rbs_jobsp() { builtin jobs -pr; }

__rbs_run() {
  __rbs_id=$1
  builtin shift
  "$@" </dev/null >"$__rbs_dir/$__rbs_id.out" 2>"$__rbs_dir/$__rbs_id.err"
  command printf '%s done %s %s 0 -\n' "$__rbs_tag" "$__rbs_id" "$?"
}

# __rbs_noalias FUNCTION ARG...: FUNCTION with aliases off, so that an eval in
# it does not expand the session's. Not for every helper: `type` hides
# aliases while they are off.
__rbs_noalias() {
  local __rbs_ea= __rbs_s
  ! builtin shopt -q expand_aliases || __rbs_ea=1
  builtin shopt -u expand_aliases
  "$@"
  __rbs_s=$?
  [[ -z $__rbs_ea ]] || builtin shopt -s expand_aliases
  builtin return $__rbs_s
}

__rbs_in() {
  (CDPATH= builtin cd -- "$1" || builtin exit 1
   builtin shift
   "$@")
}

# Interrupt: SIGINT sets a DEBUG trap that returns 2 (extdebug: "return from
# the current function or sourced file") before every command, so the running
# code unwinds frame by frame up to the request line.
__rbs_unwind() {
  local frame
  # user code runs inside the request's `.`: unwind while such a frame is left
  for frame in "${FUNCNAME[@]}"; do
    [[ $frame != source ]] || builtin return 2
  done
  builtin return 0
}

# The DEBUG trap is set in the trap string: one set inside a function is
# dropped when the function returns.
__rbs_int() {
  __rbs_intr=1
  __rbs_xd=1
  builtin shopt -q extdebug || __rbs_xd=
  builtin shopt -s extdebug
}

__rbs_arm() {
  builtin trap '[[ -z ${__rbs_running-} || -n ${__rbs_intr-} ]] || {
    __rbs_dbg=$(\builtin trap -p DEBUG)
    __rbs_int
    \builtin trap __rbs_unwind DEBUG
  }' INT
}

# The session's DEBUG trap is the one the interrupt put aside.
__rbs_unwound() {
  builtin trap - DEBUG
  [[ -n $__rbs_xd ]] || builtin shopt -u extdebug
  __rbs_tdbg=$__rbs_dbg
  __rbs_fin='__rbs_terr=$(\builtin trap -p ERR); \builtin trap - DEBUG ERR'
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
  if builtin shopt -q extglob; then "$__rbs_shell" -O extglob -n "$1"; else "$__rbs_shell" -n "$1"; fi
}

__rbs_describe() {
  local found=1
  if builtin type -a -- "$1" 2>/dev/null; then found=0; fi
  if builtin declare -p -- "$1" 2>/dev/null; then found=0; fi
  builtin return $found
}

__rbs_doc() { builtin help -- "$1" 2>/dev/null; }

__rbs_arglist() {
  case $(\builtin type -t -- "$1") in
    builtin | keyword) builtin help -s -- "$1" 2>/dev/null ;;
    function) command printf '%s "$@"\n' "$1" ;;
    *) builtin return 1 ;;
  esac
}

__rbs_complete() {
  case $1 in
    \$*) builtin compgen -v -P '$' -- "${1#\$}" ;;
    */* | \~* | .*) builtin compgen -f -- "$1" ;;
    *) builtin compgen -c -- "$1" ;;
  esac | LC_ALL=C command sort -u
}

__rbs_apropos() {
  {
    builtin compgen -c
    builtin compgen -v
  } | command grep -i -F -e "$1" | LC_ALL=C command sort -u
}

# Lines "KIND<TAB>DATA": function LINE FILE, alias, builtin, keyword, file PATH.
__rbs_whereis() {
  local loc
  loc=$(
    \builtin shopt -s extdebug
    \builtin declare -F -- "$1"
  )
  [[ -z $loc ]] || command printf 'function\t%s\n' "${loc#* }"
  case $(\builtin type -t -- "$1") in
    alias | builtin | keyword) command printf '%s\t\n' "$(\builtin type -t -- "$1")" ;;
  esac
  builtin type -aP -- "$1" 2>/dev/null | while IFS= builtin read -r loc; do
    command printf 'file\t%s\n' "$loc"
  done
  builtin return 0
}

# NUL-separated: attributes, then the value, or KEY VALUE pairs of an array.
__rbs_inspect() { __rbs_noalias __rbs_inspect_1 "$@"; }
__rbs_inspect_1() {
  local __rbs_d __rbs_k
  __rbs_d=$(\builtin declare -p -- "$1" 2>/dev/null) || builtin return 1
  __rbs_d=${__rbs_d#declare }
  __rbs_d=${__rbs_d%% *}
  command printf '%s\0' "$__rbs_d"
  case $__rbs_d in
    *[aA]*) builtin eval 'for __rbs_k in "${!'"$1"'[@]}"; do
                    command printf "%s\0%s\0" "$__rbs_k" "${'"$1"'[$__rbs_k]}"
                  done' ;;
    *) command printf '%s\0' "${!1}" ;;
  esac
}

__rbs_jobs() { builtin jobs -l; }
__rbs_kill() { builtin kill "%$1"; }

# __rbs_expand ID FIRST-WORD VARIABLE...: the words of the simple command in
# ID.code after expansion. Runs in a subshell: nothing it assigns reaches the
# session. Each VARIABLE is used in $((...)) and must hold a plain number:
# arithmetic evaluates any other value as an expression.
__rbs_expand() {
  (
    builtin set +e +u
    builtin shopt -u expand_aliases
    __rbs_t=$(<"$__rbs_dir/$1.code") || builtin exit 1
    __rbs_w=$2
    builtin shift 2
    for __rbs_v in "$@"; do
      __rbs_a=${!__rbs_v:-0}
      case ${__rbs_a#-} in
        '' | *[!0-9]*)
          command printf '%s does not hold a plain number: $((...)) would evaluate its value as an expression\n' "$__rbs_v" >&2
          builtin exit 3
          ;;
      esac
    done
    builtin set -- x "$__rbs_w"
    if [[ -n $2 ]] && __rbs_a=$(\builtin alias -- "$2" 2>/dev/null); then
      __rbs_a=${__rbs_a#*=}
      builtin eval "__rbs_a=$__rbs_a"
      __rbs_t=${__rbs_t#"$2"}
      builtin eval "builtin set -- $__rbs_t" || builtin exit 1
      command printf '%s' "$__rbs_a"
    else
      builtin eval "builtin set -- $__rbs_t" || builtin exit 1
      (($# == 0)) || command printf '%q' "$1"
      (($# == 0)) || builtin shift
    fi
    (($# == 0)) || command printf ' %q' "$@"
    command printf '\n'
  )
}

# Function trace: NAME becomes a wrapper around a copy of its body. Entries go
# to the session's trace file: "> NAME ARG..." and "< NAME = STATUS".
__rbs_tr_enter() {
  local name=$1
  builtin shift
  {
    command printf '> %s' "$name"
    (($# == 0)) || command printf ' %q' "$@"
    command printf '\n'
  } >>"$__rbs_dir/trace"
}

__rbs_tr_exit() {
  command printf '< %s = %s\n' "$1" "$2" >>"$__rbs_dir/trace"
  builtin return "$2"
}

__rbs_trace_on() { __rbs_noalias __rbs_trace_on_1 "$@"; }
__rbs_trace_on_1() {
  local body
  if ! builtin declare -F -- "$1" >/dev/null; then
    command printf '%s: not a function\n' "$1" >&2
    builtin return 1
  fi
  case " $__rbs_traced " in *" $1 "*) builtin return 0 ;; esac
  body=$(\builtin declare -f -- "$1")
  builtin eval "__rbs_orig_$1 () ${body#*$'\n'}" || builtin return 1
  builtin eval "$1 () { __rbs_tr_enter $1 \"\$@\"; __rbs_orig_$1 \"\$@\"; __rbs_tr_exit $1 \$?; }" || builtin return 1
  __rbs_traced="$__rbs_traced $1"
}

__rbs_trace_off() { __rbs_noalias __rbs_trace_off_1 "$@"; }
__rbs_trace_off_1() {
  local body name rest=
  case " $__rbs_traced " in *" $1 "*) ;; *) builtin return 0 ;; esac
  body=$(\builtin declare -f -- "$1")
  # a function redefined while traced keeps its new body
  case $body in
    *"__rbs_orig_$1 "*)
      body=$(\builtin declare -f -- "__rbs_orig_$1")
      builtin eval "$1 () ${body#*$'\n'}"
      ;;
  esac
  builtin unset -f "__rbs_orig_$1"
  for name in $__rbs_traced; do
    [[ $name == "$1" ]] || rest="$rest $name"
  done
  __rbs_traced=$rest
}

__rbs_trace_off_all() {
  local name
  for name in $__rbs_traced; do __rbs_trace_off "$name"; done
  __rbs_xtrace_off
}

# bash 4.1+: xtrace has its own descriptor, appended to the trace file.
# `exec` stays bare: `builtin exec` drops its redirections on return.
__rbs_xtrace_on() {
  [[ -n $__rbs_xtrace ]] || __rbs_ps4_user=${PS4-}
  PS4=$__rbs_ps4
  __rbs_xtrace=1
  if [[ -z $__rbs_xfd ]] && __rbs_has_xfd; then
    exec {__rbs_xfd}>>"$__rbs_dir/trace"
    BASH_XTRACEFD=$__rbs_xfd
  fi
}

__rbs_xtrace_off() { __rbs_noalias __rbs_xtrace_off_1; }
__rbs_xtrace_off_1() {
  [[ -z $__rbs_xtrace ]] || PS4=$__rbs_ps4_user
  __rbs_xtrace=
  case $__rbs_opts in *x*) __rbs_opts=${__rbs_opts%%x*}${__rbs_opts#*x} ;; esac
  if [[ -n $__rbs_xfd ]]; then
    builtin unset BASH_XTRACEFD
    builtin eval "exec $__rbs_xfd>&-" 2>/dev/null
    __rbs_xfd=
  fi
}

__rbs_has_xfd() {
  ((BASH_VERSINFO[0] > 4 || (BASH_VERSINFO[0] == 4 && BASH_VERSINFO[1] >= 1)))
}
