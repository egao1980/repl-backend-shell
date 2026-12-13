# repl-backend-shell: session helper, POSIX part.
# Sourced once by the session shell. Works in dash and in bash 3.2+.
# Control channel: the shell's own stdout. User code never writes there:
# its stdout/stderr go to per-request files in the session directory.

# __rbs_init DIR TAG SHELL BASH-HELPER ZSH-HELPER
__rbs_init() {
  __rbs_dir=$1 __rbs_tag=$2 __rbs_shell=$3
  __rbs_running= __rbs_intr= __rbs_xtrace= __rbs_opts= __rbs_ctx= __rbs_check=1 __rbs_bash= __rbs_fin=
  # __rbs_save: top-level code that stashes the session's DEBUG and ERR traps
  # after a request; __rbs_load puts them back before the next user code.
  # Between requests they are off: helper calls do not run them.
  __rbs_save= __rbs_load=
  __rbs_ps4="+$2:\${LINENO}:: "
  command chmod 700 "$1" 2>/dev/null
  command printf '%s' "$PWD" >"$1/pwd"
  if [ -n "${BASH_VERSION-}" ]; then
    . "$4" || return 1
  elif [ -n "${ZSH_VERSION-}" ]; then
    . "$5" || return 1
  fi
  command printf '%s ready\n' "$__rbs_tag"
}

# Restore the options the user code left set (-e -u -x); helpers run without them.
__rbs_opts_on() {
  case $__rbs_opts in *e*) set -e ;; esac
  case $__rbs_opts in *u*) set -u ;; esac
  case $__rbs_xtrace$__rbs_opts in *[1x]*) set -x ;; esac
}

__rbs_ctx_save() { __rbs_ctx_pwd=$PWD __rbs_ctx_old=${OLDPWD-}; }
__rbs_ctx_restore() { CDPATH= command cd -- "$__rbs_ctx_pwd" 2>/dev/null; OLDPWD=$__rbs_ctx_old; }
__rbs_arm() { :; }
__rbs_jobsp() { command jobs -p; }
__rbs_unwound() { :; }
__rbs_info_more() { :; }

# __rbs_pre ID CONTEXT: runs before the user code of request ID.
__rbs_pre() {
  __rbs_id=$1 __rbs_intr= __rbs_ctx=
  __rbs_code=$__rbs_dir/$1.code __rbs_out=$__rbs_dir/$1.out __rbs_err=$__rbs_dir/$1.err
  if [ -n "$__rbs_check" ] && ! "$__rbs_shell" -n "$__rbs_code" 2>>"$__rbs_err"; then
    return 2
  fi
  if [ -n "$2" ]; then
    __rbs_ctx_save
    if ! CDPATH= command cd -- "$2" 2>>"$__rbs_err"; then return 1; fi
    __rbs_ctx=1
  fi
  __rbs_arm
  __rbs_running=1
  __rbs_opts_on
}

# __rbs_post STATUS: runs after the user code, reports on the control channel.
__rbs_post() {
  {
    __rbs_st=$1
    [ -z "$__rbs_running" ] || __rbs_opts=$-
    set +e +u +x
  } 2>/dev/null
  __rbs_running= __rbs_fin=$__rbs_save
  # the request line evals __rbs_fin: a trap removed here comes back on return
  [ -z "$__rbs_intr" ] || __rbs_unwound
  [ -z "$__rbs_ctx" ] || __rbs_ctx_restore
  __rbs_ctx=
  command printf '%s' "$PWD" >"$__rbs_dir/pwd"
  __rbs_jobsp >"$__rbs_dir/jobs" 2>/dev/null
  __rbs_jobs=0
  [ ! -s "$__rbs_dir/jobs" ] || __rbs_jobs=1
  # the reply goes out from __rbs_fin, after the traps are put aside: the
  # next request may come as soon as it is read
  __rbs_done="$__rbs_tag done $__rbs_id $__rbs_st ${__rbs_intr:-0} $__rbs_jobs"
  __rbs_fin="$__rbs_fin
\\command printf '%s\\n' \"\$__rbs_done\""
}

# __rbs_run ID FUNCTION ARG...: a helper call; its output goes to ID.out / ID.err.
__rbs_run() {
  __rbs_id=$1
  shift
  "$@" </dev/null >"$__rbs_dir/$__rbs_id.out" 2>"$__rbs_dir/$__rbs_id.err"
  command printf '%s done %s %s 0 -\n' "$__rbs_tag" "$__rbs_id" "$?"
}

# __rbs_in DIRECTORY FUNCTION ARG...: a look-up in another directory.
__rbs_in() {
  (CDPATH= command cd -- "$1" || exit 1
   shift
   "$@")
}

__rbs_info() {
  command printf 'pid=%s\nos=%s\n' "$$" "$(\command uname -s 2>/dev/null)"
  # process group: POSIX ps, else the PGID column of the MSYS / Cygwin ps
  __rbs_pgid=$(\command ps -o pgid= -p "$$" 2>/dev/null) ||
    __rbs_pgid=$(\command ps -p "$$" 2>/dev/null | \command awk 'NR == 2 { print $3 }')
  command printf 'pgid=%s\n' "$__rbs_pgid"
  __rbs_info_more
}

# __rbs_syntax FILE: parse FILE without running it.
__rbs_syntax() { "$__rbs_shell" -n "$1"; }
__rbs_syntax_id() { __rbs_syntax "$__rbs_dir/$1.code"; }

# __rbs_resolve NAME: set __rbs_unit to the file `.` should read, or fail.
__rbs_resolve() {
  case $1 in
    /* | [A-Za-z]:[\\/]*) __rbs_unit=$1 ;;
    *) __rbs_unit=$PWD/$1 ;;
  esac
  if [ ! -f "$__rbs_unit" ] || [ ! -r "$__rbs_unit" ]; then
    command printf '%s: cannot read the file\n' "$1" >&2
    return 1
  fi
  [ -z "$__rbs_check" ] || "$__rbs_shell" -n "$__rbs_unit"
}

# __rbs_check_file NAME: print the file NAME means, parse it.
__rbs_check_file() {
  __rbs_resolve "$1" >/dev/null 2>&1 || {
    command printf '%s: cannot read the file\n' "$1" >&2
    return 1
  }
  command printf '%s\n' "$__rbs_unit"
  __rbs_syntax "$__rbs_unit"
}

__rbs_describe() {
  __rbs_found=1
  if command -v "$1" >/dev/null 2>&1; then
    command type "$1"
    __rbs_found=0
  fi
  case $1 in
    '' | [0-9]* | *[!A-Za-z0-9_]*) ;;
    *) if eval "[ -n \"\${$1+x}\" ]"; then
         eval "\\command printf '%s=%s\\n' \"\$1\" \"\${$1}\""
         __rbs_found=0
       fi ;;
  esac
  return $__rbs_found
}

__rbs_xtrace_on() {
  [ -n "$__rbs_xtrace" ] || __rbs_ps4_user=${PS4-}
  PS4=$__rbs_ps4
  __rbs_xtrace=1
}

__rbs_xtrace_off() {
  [ -z "$__rbs_xtrace" ] || PS4=$__rbs_ps4_user
  __rbs_xtrace=
  case $__rbs_opts in *x*) __rbs_opts=${__rbs_opts%%x*}${__rbs_opts#*x} ;; esac
}

__rbs_trace_off_all() { __rbs_xtrace_off; }
