# repl-backend-shell

A shell session backend for [`repl-protocol`](https://github.com/egao1980/repl-protocol). One bash (or plain `sh`) process stays alive, and you drive it with the same calls as a live Lisp image: `repl-eval`, `repl-interrupt`, `repl-load-system`, `repl-compile-string`, look-up, trace, inspect.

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

- `repl-spawn` starts `bash --noprofile --norc` with `process-protocol`. When bash is not on `PATH` it starts `sh`. `(make-shell-backend :program "dash")` picks another shell.
- Each session has a private temp directory. An evaluation's code is written to a file there and sourced at the top level of the session shell, so variables, functions, aliases, options, positional parameters and the directory stay for the next call.
- User code writes to per-call files. The shell's own stdout carries only the helper's "done" lines. Nothing scans user output for markers.
- User code reads `/dev/null` as stdin.
- The helpers are two shell files in `shell/` (`session.sh` for any POSIX shell, `session-bash.sh` for bash), loaded from the system directory.

## Results

- `repl-eval` returns an `eval-result`. `values` is the exit status as a string, like `("0")`. `output` is stdout followed by stderr.
- A nonzero status is a normal result. There is no debugger in this version.
- `:timeout` signals `repl-timeout` with the restarts `keep-waiting` and `interrupt`. A caller that gives up leaves the command running; its output then shows up in `repl-output`.
- `:context` is a directory for one call (`:package` is the same argument). The directory, `OLDPWD` and the directory stack come back afterwards, also when the code calls `cd` or `pushd`.
- Output that background jobs write after their evaluation goes to `repl-output` and to the `:output` listener.
- `repl-interrupt` sends SIGINT to the shell's process group. bash then leaves every running function and sourced file and reports an aborted result. The session keeps its state.
- Calls from several threads are queued; the shell runs them one after another.

## Operations

- `repl-load-system name`: source a file. A relative name is taken from the session's directory.
- `repl-compile-string`: parse the code with `bash -n` first. Code that does not parse runs nothing, and the notes carry line numbers (moved by `:filename` / `:position`). Code that parses is evaluated. Success means it parsed and returned status 0.
- `repl-compile-file`: the same check for a file, then source it (`:load nil` skips that).
- `repl-describe`: `type -a`, and `declare -p` for a variable.
- `repl-documentation`: `help` for builtins and keywords.
- `repl-arglist`: the `help -s` synopsis of a builtin, `name "$@"` for a function.
- `repl-completions`: commands for a plain prefix, variables for `$prefix`, files for a prefix with a slash. `repl-apropos`: command and variable names that contain the pattern.
- `repl-find-definitions`: file and line of a function (bash `extdebug`), the path of a program.
- `repl-macroexpand`: the words of one simple command after alias, variable, brace, tilde and glob expansion, printed with `%q`. It runs in a subshell, so it changes no session variable. It refuses, with `shell-refused`, text with command substitution, `$((…))` that assigns, `${x:=…}`, `${x:?…}`, redirections, or more than one simple command. Variables used in `$((…))` must hold plain numbers.
- `repl-trace conn "name"`: wraps one function. Each call gives two `:trace` events: `> name args` and `< name = status`. `repl-trace conn :all` turns on `set -x` for evaluations, with a `PS4` of file, line and function.
- `repl-inspect conn "NAME"`: a variable. The title names its kind (string, integer, indexed array, associative array). Array elements open with `repl-inspect-part`; `repl-inspector-pop` goes back.
- `repl-list-threads`: the shell as entry 0, then the jobs. `repl-kill-thread n`: `kill %n`.
- `repl-connection-info`: `:language :shell`, the shell's name, version and pid; `:context` is the current directory.
- `repl-connect` signals `repl-not-supported`: a session is always spawned.
- `repl-disconnect` ends the shell and removes the temp directory. With `:kill t` it kills the whole process group, background jobs included.

## Capabilities

`repl-capabilities` is worked out per connection from the shell that runs.

| Capability | bash ≥ 4.1 | bash 3.2 | sh |
|------------|:---:|:---:|:---:|
| `:eval` `:output` `:eval-context` | yes | yes | yes |
| `:load-unit` `:reload-unit` | yes | yes | yes |
| `:compile-string` `:compile-file` `:compiler-notes` `:redefine-function` | yes | yes | yes |
| `:describe` | yes | yes | yes (`type`) |
| `:trace-all` | yes, own descriptor (`BASH_XTRACEFD`) | yes, lines picked out of stderr by `PS4` | yes, lines picked out of stderr by `PS4` |
| `:interrupt` | yes | yes | no |
| `:documentation` `:arglist` `:completions` `:apropos` | yes | yes | no |
| `:find-definitions` `:macroexpand` | yes | yes | no |
| `:trace-function` `:trace-values` | yes | yes | no |
| `:inspect` | yes | yes, no associative arrays | no |
| `:threads` `:kill-thread` | yes | yes | no |

- `:interrupt` also needs a `process-protocol` backend with process groups.
- Not claimed by any shell: `:break-on-error`, `:backtrace`, `:step`, `:restarts`, `:namespaces`, `:xref`, `:channels`.
- An `sh` that is bash in POSIX mode (macOS) reports as bash, with the feature `posix-mode`.

## Limits

- The session shell is non-interactive. What ends a script ends the session: `exit`, a failing command under `set -e`, an unset variable under `set -u`, `${x:?}`. The pending call then signals `repl-connection-error`.
- A program that ignores SIGINT keeps running after `repl-interrupt`. `repl-disconnect :kill t` stops it.
- When user code sets its own `DEBUG` trap and then calls a function, an interrupt inside that function may stop only that function.
- On bash older than 4.1 and on `sh`, a trace line that follows stderr text without a newline stays in the output.
- Tested here on macOS with bash 3.2.57, dash, and `/bin/sh` (bash in POSIX mode).

## Tests

```sh
cl-repo test
```

Rove. The suite runs `repl-protocol/conformance:run-capability-conformance` with shell phrases for bash, for `sh` and for dash, plus its own tests. A test whose shell is not installed is skipped.

## License

MIT
