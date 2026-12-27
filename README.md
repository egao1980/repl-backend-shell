# repl-backend-shell

A shell session backend for [`repl-protocol`](https://github.com/egao1980/repl-protocol). One bash, zsh or plain `sh` process stays alive, and you drive it with the same calls as a live Lisp image: `repl-eval`, `repl-interrupt`, `repl-load-system`, `repl-compile-string`, look-up, trace, inspect.

```lisp
(asdf:load-system "repl-backend-shell")
(asdf:load-system "process-backend-uiop")
(process-backend-uiop:use-uiop-process-backend)

(let ((conn (stack-repl:repl-spawn (repl-backend-shell:make-shell-backend))))
  (unwind-protect
       (progn
         (stack-repl:repl-eval conn "greet() { echo \"hello $1\"; }; cd /usr")
         (stack-repl:repl-eval conn "greet world; ls nope")
         ;; → values ("1"), output "hello world" + the error text of ls
         (stack-repl:repl-eval conn "pwd" :context "/tmp")        ; /tmp for this call only
         (stack-repl:repl-macroexpand conn "echo $HOME/*.txt")    ; the words after expansion
         (stack-repl:repl-find-definitions conn "greet"))
    (stack-repl:repl-disconnect conn :kill t)))
```

## How it works

- `repl-spawn` starts `bash --noprofile --norc` with `process-protocol`. When bash is not on `PATH` it starts `sh`. `(make-shell-backend :program "zsh")` starts `zsh -f`; `:program "dash"` or a path picks another shell.
- Each session has a private temp directory. An evaluation's code is written to a file there and sourced at the top level of the session shell, so variables, functions, aliases, options, positional parameters and the directory stay for the next call.
- User code writes to per-call files. The shell's own stdout carries only the helper's "done" lines. Nothing scans user output for markers.
- User code reads `/dev/null` as stdin.
- The helpers are three shell files in `shell/` (`session.sh` for any POSIX shell, `session-bash.sh` for bash, `session-zsh.sh` for zsh), loaded from the system directory.
- `*session-root*` names another parent for the session directories. Any path works, also one with spaces, quotes, `~` or `$`.
- Look-ups and the other helper calls run no session code (0.3.1). They call builtins through `builtin` and programs through `command`, so a function or alias named `type`, `help`, `compgen`, `sort` and the like does not run; the request lines quote their command words. The session's `DEBUG` and `ERR` traps are put aside between calls and come back for the next evaluation, so they do not fire on a look-up.

## Results

- `repl-eval` returns an `eval-result`. `values` is the exit status as a string, like `("0")`. `output` is stdout followed by stderr.
- A nonzero status is a normal result. There is no debugger in this version.
- `:timeout` signals `repl-timeout` with the restarts `keep-waiting` and `interrupt`. A caller that gives up leaves the command running; its output then shows up in `repl-output`.
- `:context` is a directory for one call (`:package` is the same argument). The directory, `OLDPWD` and the directory stack come back afterwards, also when the code calls `cd` or `pushd`.
- Output that background jobs write after their evaluation goes to `repl-output` and to the `:output` listener.
- `repl-interrupt` sends SIGINT to the shell's process group. bash and zsh then leave every running function and sourced file and report an aborted result. The session keeps its state.
- Calls from several threads are queued; the shell runs them one after another.

## Operations

- `repl-load-system name`: source a file. A relative name is taken from the session's directory.
- `repl-compile-string`: parse the code with `bash -n` (`zsh -n`, `sh -n`) first. Code that does not parse runs nothing, and the notes carry line numbers (moved by `:filename` / `:position`). Code that parses is evaluated. Success means it parsed and returned status 0.
- `repl-compile-file`: the same check for a file, then source it (`:load nil` skips that).
- `repl-describe`: `type -a`, and `declare -p` for a variable. zsh: `whence -va`, the function body, `typeset -p`.
- `repl-documentation`: `help` for builtins and keywords (bash only: zsh has no help text outside its line editor).
- `repl-arglist`: the `help -s` synopsis of a builtin, `name "$@"` for a function (bash only).
- `repl-completions`: commands for a plain prefix, variables for `$prefix`, files for a prefix with a slash. `repl-apropos`: command and variable names that contain the pattern. bash asks `compgen`; zsh reads its `commands`, `functions`, `aliases`, `builtins` and `parameters` tables.
- `repl-find-definitions`: file and line of a function, the path of a program. bash knows the line (`extdebug`). zsh knows the file (`functions_source`); the line is found by reading the file for the definition.
- `repl-macroexpand`: the words of one simple command after alias, variable, brace, tilde and glob expansion, printed with `%q`. It runs in a subshell, so it changes no session variable. It refuses, with `shell-refused`, text with command substitution, `$((…))` that assigns, `${x:=…}`, `${x:?…}`, redirections, or more than one simple command. Variables used in `$((…))` must hold plain numbers. In zsh it also refuses `=(…)`, `<(…)`, `$[…]`, `${(flags)…}`, `$name[…]` and glob qualifiers, and it leaves aliases other than the first word alone.
- `repl-trace conn "name"`: wraps one function. Each call gives two `:trace` events: `> name args` and `< name = status`. `repl-trace conn :all` turns on `set -x` for evaluations, with a `PS4` of file, line and function. Trace events arrive when the evaluation ends; with `BASH_XTRACEFD` (bash ≥ 4.1) the lines of background jobs arrive later, as they are written.
- `repl-inspect conn "NAME"`: a variable. The title names its kind (string, integer, indexed array, associative array). Array elements open with `repl-inspect-part`; `repl-inspector-pop` goes back.
- `repl-list-threads`: the shell as entry 0, then the jobs. `repl-kill-thread n`: `kill %n`. The numbers are the shell's job numbers; zsh starts them above 1.
- `repl-connection-info`: `:language :shell`, the shell's name, version ("unknown" for dash and other shells that do not say, 0.4.1) and pid; `:context` is the current directory.
- `repl-connect` signals `repl-not-supported`: a session is always spawned.
- `repl-disconnect` ends the shell and removes the temp directory. With `:kill t` it kills the whole process group, background jobs included.

## Capabilities

`repl-capabilities` is worked out per connection from the shell that runs.

| Capability | bash ≥ 4.1 | bash 3.2 | zsh | sh |
|------------|:---:|:---:|:---:|:---:|
| `:eval` `:output` `:eval-context` | yes | yes | yes | yes |
| `:load-unit` `:reload-unit` | yes | yes | yes | yes |
| `:compile-string` `:compile-file` `:compiler-notes` `:redefine-function` | yes | yes | yes | yes |
| `:describe` | yes | yes | yes | yes (`type`) |
| `:trace-all` | yes, own descriptor (`BASH_XTRACEFD`) | yes, lines picked out of stderr by `PS4` | yes, by `PS4` | yes, by `PS4` |
| `:interrupt` | yes | yes | yes | no |
| `:documentation` `:arglist` | yes | yes | no | no |
| `:completions` `:apropos` | yes | yes | yes | no |
| `:find-definitions` `:macroexpand` | yes | yes | yes | no |
| `:trace-function` `:trace-values` | yes | yes | yes | no |
| `:inspect` | yes | yes, no associative arrays | yes | no |
| `:threads` `:kill-thread` | yes | yes | yes | no |

- `:interrupt` is claimed when the shell leads its own process group (`ps` says so at start). That needs a `process-protocol` backend with process groups.
- Without `:interrupt`, `repl-interrupt` signals `repl-not-supported` and a `repl-timeout` offers only `keep-waiting`.
- Not claimed by any shell: `:break-on-error`, `:backtrace`, `:step`, `:restarts`, `:namespaces`, `:xref`, `:channels`.
- An `sh` that is bash in POSIX mode (macOS) reports as bash, with the feature `posix-mode`.
- Calls from several Lisp threads share one connection (0.4.0): replies come by id, each with its own output; `repl-concurrent-p` is true (repl-protocol#60).

## Limits

- The session shell is non-interactive. What ends a script ends the session: `exit`, a failing command under `set -e`, an unset variable under `set -u`, `${x:?}`. The pending call then signals `repl-connection-error`. When the shell exits or is killed the listener gets `:closed` with a reason, once (0.3.0, repl-protocol 0.6.0); `repl-disconnect` sends none.
- A program that ignores SIGINT keeps running after `repl-interrupt`. `repl-disconnect :kill t` stops it.
- When user code sets its own `DEBUG` trap and then calls a function, an interrupt inside that function may stop only that function.
- bash: `builtin`, `command`, `local`, `[` and the POSIX special builtins in the shared helper are still looked up by name. Code sourced by `.` does not see the `DEBUG` trap, so in bash an evaluation cannot remove it; a `DEBUG` trap fires on the request line, not inside the evaluated code (that is how bash `.` works).
- On bash older than 4.1 and on `sh`, a trace line that follows stderr text without a newline stays in the output.
- zsh: `m['k 2']=v` keeps the quotes in the key; that is zsh, the inspector shows what is stored.
- Tested on macOS with bash 5.3 and 3.2.57 (both in one run), zsh 5.9, dash, and `/bin/sh` (bash in POSIX mode). CI runs Linux, macOS and Windows.

## Windows

- The shell is the bash of Git for Windows (MSYS). Paths go to it in the Windows form with forward slashes (`C:/Users/…`), which both sides take.
- `kill` and `ps` there work with MSYS process ids, so the interrupt is sent by a second run of the session's own bash.
- Git bash claims the full bash set, `:interrupt` included; CI runs the suite there.

## Tests

```sh
cl-repo test
```

Rove. The suite runs `repl-protocol/conformance:run-capability-conformance` with shell phrases for bash, zsh, `sh` and dash, plus its own tests. Most tests run once per installed shell: the `bash` on `PATH`, `/bin/bash` when it is another version, and zsh. A test whose shell is not installed is skipped; a check of a capability runs when the connection has it.

## License

MIT
