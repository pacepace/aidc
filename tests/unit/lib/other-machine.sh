#!/usr/bin/env bash
# Sourced by the tests of connections to another machine: an `ssh` that runs the command it is given in a
# shell with another HOME and almost nothing in its environment, as sshd does, so quoting, PATH and exit
# codes are really exercised. Nothing leaves this machine.
#
#   other_machine <dir> <home>
#       Writes ssh, ssh-copy-id, ssh-add, ssh-keygen and the other machine's login shell into <dir>.
#       That shell's PATH is <dir> (the stubs) and the system's: aidc is not on it, and is found in
#       <home>/.local/bin, where this puts it.
#       ssh logs "ssh: <args>" to $LOG, and obeys these files in <dir>:
#         ssh.says    refused, away, unknown or changed: what ssh fails with
#         ssh.shell   the shell that person has there (default bash)
#         ssh.config  what ssh -G says of an address (default: the host itself, port 22)
#         ssh.slow    seconds to wait first
#       ssh-copy-id ends "refused" and "unknown", as it does.
# The test makes docker and kubectl itself (lib/stub-tools.sh), before or after.

other_machine() {
    local dir="$1" home="$2" root tool
    root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)"
    mkdir -p "$dir" "$home/.local/bin" "$home/.config/aidc"
    cat > "$dir/ssh" <<STUB_OTHER_SSH
#!/bin/bash
d='$dir' home='$home' log='$LOG'
STUB_OTHER_SSH
    cat >> "$dir/ssh" <<'STUB_OTHER_SSH_BODY'
printf 'ssh: %s\n' "$*" >> "$log"
said=/dev/stderr tty=0
[ "$1" != -G ] || { cat "$d/ssh.config" 2>/dev/null || printf 'hostname %s\nport 22\n' "${3#*@}"; exit 0; }
while [ $# -gt 0 ]; do
    case "$1" in -E) said="$2"; shift 2 ;; -o) shift 2 ;; -t) tty=1; shift ;; -T) shift ;; --) shift; break ;; *) echo "ssh stub: $1?" >&2; exit 64 ;; esac
done
to="$1" cmd="$2"
# An aidc that is really installed on this machine is not the other machine's.
for p in /opt/homebrew/bin /usr/local/bin /home/linuxbrew/.linuxbrew/bin; do cmd="${cmd//"$p":/}"; done
[ ! -f "$d/ssh.slow" ] || sleep "$(cat "$d/ssh.slow")"
case "$(cat "$d/ssh.says" 2>/dev/null)" in
    refused) echo "$to: Permission denied (publickey)." >> "$said"; exit 255 ;;
    away) echo "ssh: connect to host $to port 22: No route to host" >> "$said"; exit 255 ;;
    unknown) echo "Host key verification failed." >> "$said"; exit 255 ;;
    changed) printf '@@@@@\n@ WARNING: REMOTE HOST IDENTIFICATION HAS CHANGED! @\nHost key verification failed.\n' >> "$said"; exit 255 ;;
esac
cd "$home" || exit 1
[ "$tty" = 0 ] || tty="TERM=${TERM:-dumb}"
exec env -i HOME="$home" USER=other SHELL="$d/login-shell" PATH="$d:/usr/bin:/bin" STUB_TTY="$tty" ${STUB_THERE:-} "$(cat "$d/ssh.shell" 2>/dev/null || echo bash)" -c "$cmd"
STUB_OTHER_SSH_BODY
    # What aidc needs there, when this machine has it outside the system's folders.
    for tool in jq yq tmux python3 envsubst; do
        [ -x "/usr/bin/$tool" ] || [ -e "$dir/$tool" ] || ! command -v "$tool" >/dev/null || ln -s "$(command -v "$tool")" "$dir/$tool"
    done
    # The login shell there: what it is asked for is its environment.
    printf '#!/bin/bash\n[ "$*" = "-lc env" ] || { echo "login shell stub: $*" >&2; exit 64; }\nexport PATH="%s:/usr/bin:/bin"\nexec env\n' "$dir" > "$dir/login-shell"
    printf '#!/bin/bash\nprintf "ssh-copy-id: %%s\\n" "$*" >> "%s"\ncase "$(cat "%s/ssh.says" 2>/dev/null)" in refused|unknown) rm "%s/ssh.says" ;; esac\n' "$LOG" "$dir" "$dir" > "$dir/ssh-copy-id"
    printf '#!/bin/bash\nexit 1\n' > "$dir/ssh-add"
    printf '#!/bin/bash\nprintf "ssh-keygen: %%s\\n" "$*" >> "%s"\n' "$LOG" > "$dir/ssh-keygen"
    printf '#!/bin/bash\nexec bash "%s/scripts/aidc" "$@"\n' "$root" > "$home/.local/bin/aidc"
    chmod +x "$dir"/ssh "$dir"/ssh-* "$dir/login-shell" "$home/.local/bin/aidc"
}

# A command run with a terminal: what it says, with <answer> typed.
term() {
    python3 - "$@" <<'PY_OTHER_TERM'
import os, pty, sys
answer, cmd = sys.argv[1], sys.argv[2:]
pid, fd = pty.fork()
if pid == 0:
    os.execvp(cmd[0], cmd)
os.write(fd, answer.encode() + b"\n")
said = b""
while True:
    try:
        part = os.read(fd, 4096)
    except OSError:
        break
    if not part:
        break
    said += part
sys.stdout.write(said.decode(errors="replace").replace("\r", ""))
status = os.waitpid(pid, 0)[1]
sys.exit(os.WEXITSTATUS(status) if os.WIFEXITED(status) else 1)
PY_OTHER_TERM
}
