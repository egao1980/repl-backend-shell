# repl-backend-shell: session helper, zsh part (5.x).
# Sourced by __rbs_init when the session shell is zsh. The request line runs
# the user code in a try block; its always block calls __rbs_post, so an
# interrupt or a fatal error still reports and the session goes on.

builtin zmodload zsh/parameter 2>/dev/null
__rbs_zsh=1 __rbs_check= __rbs_xon= __rbs_traced= __rbs_tset= __rbs_tl=
__rbs_ps4="+$__rbs_tag:%x:%I:%N: "

__rbs_info_more() { builtin print -r -- "zsh=$ZSH_VERSION"; }

# Helpers call builtins through `builtin` and programs through `command`: a
# session function of the same name does not run (`builtin` and `command` are
# precommand modifiers in zsh). The DEBUG and ERR traps of the session are
# stashed after each request and put back before the next user code; between
# requests they are off, so helper calls do not run them. A trap set in a
# function stays (no localtraps here).

# __rbs_tset: code that sets the stashed traps again.
__rbs_traps_save() {
  local -a __rbs_w
  local __rbs_i __rbs_f
  __rbs_tset=
  builtin trap >"$__rbs_dir/traps"
  __rbs_w=(${(z)"$(<"$__rbs_dir/traps")"})
  for (( __rbs_i = 1; __rbs_i + 3 <= $#__rbs_w; __rbs_i++ )); do
    [[ ${__rbs_w[__rbs_i]} == trap && ${__rbs_w[__rbs_i + 1]} == -- &&
       ${__rbs_w[__rbs_i + 3]} == (DEBUG|ERR|ZERR) ]] || continue
    [[ $__rbs_i == 1 || ${__rbs_w[__rbs_i - 1]} == ";" ]] || continue
    __rbs_tset+="\\builtin trap -- ${__rbs_w[__rbs_i + 2]} ${__rbs_w[__rbs_i + 3]}; "
  done
  # a trap written as a function: TRAPDEBUG, TRAPZERR
  for __rbs_f in TRAPDEBUG TRAPZERR; do
    (( ! ${+functions[$__rbs_f]} )) || __rbs_tset+="functions[$__rbs_f]=${(q)functions[$__rbs_f]}; "
  done
  builtin trap - DEBUG ZERR
}

__rbs_traps_load() {
  builtin eval "$__rbs_tset"
  __rbs_tl=1
}

__rbs_ctx_save() {
  builtin emulate -L zsh
  __rbs_ctx_pwd=$PWD __rbs_ctx_old=$OLDPWD
  __rbs_ctx_stack=("${dirstack[@]}")
}

__rbs_ctx_restore() {
  builtin emulate -L zsh
  # through the old directory: `cd -` goes by what zsh itself remembers
  builtin cd -q -- "$__rbs_ctx_old" 2>/dev/null
  builtin cd -q -- "$__rbs_ctx_pwd" 2>/dev/null
  dirstack=("${__rbs_ctx_stack[@]}")
}

# __rbs_pre ID CONTEXT. Options set here stay: zsh keeps them past a function,
# except xtrace, which the request line turns on itself (__rbs_xon).
__rbs_pre() {
  __rbs_id=$1 __rbs_intr= __rbs_ctx= __rbs_xon=
  __rbs_code=$__rbs_dir/$1.code __rbs_out=$__rbs_dir/$1.out __rbs_err=$__rbs_dir/$1.err
  if [[ -n $2 ]]; then
    __rbs_ctx_save
    builtin cd -q -- "$2" 2>>"$__rbs_err" || builtin return 1
    __rbs_ctx=1
  fi
  # a nonzero return makes zsh treat the signal as an interrupt: it unwinds
  TRAPINT() {
    [[ -n ${__rbs_running-} ]] || builtin return 0
    builtin return 130
  }
  __rbs_running=1
  [[ -z $__rbs_xtrace && $__rbs_opts != *x* ]] || __rbs_xon=1
  [[ $__rbs_opts != *e* ]] || builtin set -e
  [[ $__rbs_opts != *u* ]] || builtin set -u
  __rbs_traps_load
  builtin return 0
}

# __rbs_post STATUS INTERRUPTED
__rbs_post() {
  {
    __rbs_st=$1
    [[ -z $__rbs_running ]] || __rbs_opts=$-
    builtin set +e +u +x
  } 2>/dev/null
  [[ -z $__rbs_tl ]] || __rbs_traps_save
  __rbs_tl=
  [[ $2 != 1 ]] || __rbs_intr=1
  __rbs_running=
  [[ -z $__rbs_ctx ]] || __rbs_ctx_restore
  __rbs_ctx=
  builtin print -rn -- "$PWD" >"$__rbs_dir/pwd"
  __rbs_jobs=0
  (( ${#jobstates} == 0 )) || __rbs_jobs=1
  builtin print -r -- "$__rbs_tag done $__rbs_id $__rbs_st ${__rbs_intr:-0} $__rbs_jobs"
}

__rbs_run() {
  __rbs_id=$1
  builtin shift
  "$@" </dev/null >"$__rbs_dir/$__rbs_id.out" 2>"$__rbs_dir/$__rbs_id.err"
  builtin print -r -- "$__rbs_tag done $__rbs_id $? 0 -"
}

__rbs_in() {
  (
    builtin cd -q -- "$1" || builtin exit 1
    builtin shift
    "$@"
  )
}

__rbs_syntax() { "$__rbs_shell" -f -n "$1"; }

__rbs_describe() {
  builtin emulate -L zsh
  local __rbs_found=1 __rbs_text
  __rbs_text=$(\builtin whence -va -- "$1" 2>/dev/null)
  if [[ -n $__rbs_text && $__rbs_text != *"not found" ]]; then
    builtin print -r -- "$__rbs_text"
    (( ! ${+functions[$1]} )) || builtin functions -- "$1"
    __rbs_found=0
  fi
  if (( ${+parameters[$1]} )) && typeset -p -- "$1" 2>/dev/null; then __rbs_found=0; fi
  builtin return $__rbs_found
}

__rbs_names() {
  builtin print -rl -- ${(k)commands} ${(k)functions} ${(k)aliases} ${(k)builtins} $reswords
}

__rbs_complete() {
  builtin emulate -L zsh
  local -a found
  case $1 in
    \$*) found=(\$${^${(M)${(k)parameters}:#${(b)1#\$}*}}) ;;
    */* | .*) found=("$1"*(N)) ;;
    *) found=(${(M)${(f)"$(\__rbs_names)"}:#${(b)1}*}) ;;
  esac
  (( $#found == 0 )) || builtin print -rl -- $found | LC_ALL=C command sort -u
}

__rbs_apropos() {
  builtin emulate -L zsh
  builtin setopt extendedglob
  local -a found
  found=(${(M)${(f)"$(\__rbs_names)"}:#(#i)*${(b)1}*} ${(M)${(k)parameters}:#(#i)*${(b)1}*})
  (( $#found == 0 )) || builtin print -rl -- $found | LC_ALL=C command sort -u
}

# Lines "KIND<TAB>DATA": function ? FILE (zsh keeps no line), alias, builtin,
# keyword, file PATH.
__rbs_whereis() {
  builtin emulate -L zsh
  local __rbs_p
  (( ! ${+functions[$1]} )) || builtin print -r -- "function"$'\t'"? ${functions_source[$1]-}"
  (( ! ${+aliases[$1]} )) || builtin print -r -- "alias"$'\t'
  (( ! ${+builtins[$1]} )) || builtin print -r -- "builtin"$'\t'
  (( ! ${reswords[(Ie)$1]} )) || builtin print -r -- "keyword"$'\t'
  for __rbs_p in ${(f)"$(\builtin whence -pa -- "$1" 2>/dev/null)"}; do
    [[ $__rbs_p != /* ]] || builtin print -r -- "file"$'\t'"$__rbs_p"
  done
  builtin return 0
}

# NUL-separated: attributes (as bash's declare flags), then the value, or
# KEY VALUE pairs of an array.
__rbs_inspect() {
  builtin emulate -L zsh
  (( ${+parameters[$1]} )) || builtin return 1
  local __rbs_t=${parameters[$1]} __rbs_f=- __rbs_k
  local -a __rbs_v
  case $__rbs_t in
    association*) __rbs_f=A ;;
    array*) __rbs_f=a ;;
    integer*) __rbs_f=i ;;
  esac
  [[ $__rbs_t != *export* ]] || __rbs_f+=x
  [[ $__rbs_t != *readonly* ]] || __rbs_f+=r
  builtin print -rn -- "$__rbs_f"$'\0'
  case $__rbs_f in
    A*)
      __rbs_v=("${(@Pkv)1}")
      for (( __rbs_k = 1; __rbs_k < $#__rbs_v; __rbs_k += 2 )); do
        builtin print -rn -- "${__rbs_v[__rbs_k]}"$'\0'"${__rbs_v[__rbs_k + 1]}"$'\0'
      done
      ;;
    a*)
      __rbs_v=("${(@P)1}")
      for (( __rbs_k = 1; __rbs_k <= $#__rbs_v; __rbs_k++ )); do
        builtin print -rn -- "$__rbs_k"$'\0'"${__rbs_v[__rbs_k]}"$'\0'
      done
      ;;
    *) builtin print -rn -- "${(P)1}"$'\0' ;;
  esac
}

__rbs_jobs() { builtin jobs -l; }
__rbs_kill() { builtin kill "%$1"; }

# __rbs_expand ID FIRST-WORD VARIABLE...: as in bash. Aliases are off in the
# subshell: a global alias could bring in anything.
__rbs_expand() {
  (
    builtin set +e +u
    builtin setopt noaliases
    __rbs_t=$(<"$__rbs_dir/$1.code") || builtin exit 1
    __rbs_w=$2
    builtin shift 2
    for __rbs_v in "$@"; do
      __rbs_a=${(P)__rbs_v:-0}
      if [[ ${__rbs_a#-} != <-> ]]; then
        builtin print -u2 -r -- "$__rbs_v does not hold a plain number: \$((...)) would evaluate its value as an expression"
        builtin exit 3
      fi
    done
    if [[ -n $__rbs_w ]] && (( ${+aliases[$__rbs_w]} )); then
      __rbs_a=${aliases[$__rbs_w]}
      __rbs_t=${__rbs_t#"$__rbs_w"}
      builtin eval "builtin set -- $__rbs_t" || builtin exit 1
      builtin print -rn -- "$__rbs_a"
    else
      builtin eval "builtin set -- $__rbs_t" || builtin exit 1
      if (( $# )); then
        builtin print -rn -- "${(q)1}"
        builtin shift
      fi
    fi
    (( $# == 0 )) || builtin print -rn -- " ${(j: :)${(q)@}}"
    builtin print
  )
}

# Function trace: as in bash, through the functions table.
__rbs_tr_enter() {
  local __rbs_n=$1
  builtin shift
  {
    builtin printf '> %s' "$__rbs_n"
    (( $# == 0 )) || builtin printf ' %q' "$@"
    builtin printf '\n'
  } >>"$__rbs_dir/trace"
}

__rbs_tr_exit() {
  builtin printf '< %s = %s\n' "$1" "$2" >>"$__rbs_dir/trace"
  builtin return "$2"
}

__rbs_trace_on() {
  builtin emulate -L zsh
  if (( ! ${+functions[$1]} )); then
    builtin print -u2 -r -- "$1: not a function"
    builtin return 1
  fi
  [[ " $__rbs_traced " != *" $1 "* ]] || builtin return 0
  functions[__rbs_orig_$1]=${functions[$1]}
  functions[$1]="__rbs_tr_enter ${(q)1} \"\$@\"; __rbs_orig_$1 \"\$@\"; __rbs_tr_exit ${(q)1} \$?"
  __rbs_traced="$__rbs_traced $1"
}

__rbs_trace_off() {
  builtin emulate -L zsh
  local -a __rbs_names
  [[ " $__rbs_traced " == *" $1 "* ]] || builtin return 0
  # a function redefined while traced keeps its new body
  [[ ${functions[$1]-} != *"__rbs_orig_$1 "* ]] || functions[$1]=${functions[__rbs_orig_$1]}
  builtin unfunction -- "__rbs_orig_$1" 2>/dev/null
  __rbs_names=(${=__rbs_traced})
  __rbs_traced=${(j: :)__rbs_names:#$1}
}

__rbs_trace_off_all() {
  builtin emulate -L zsh
  local __rbs_n
  for __rbs_n in ${=__rbs_traced}; do __rbs_trace_off "$__rbs_n"; done
  __rbs_xtrace_off
}
