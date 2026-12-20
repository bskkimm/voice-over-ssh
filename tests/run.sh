#!/usr/bin/env bash
# Tests for bin/mic-tunnel and bin/mic-tunnel-server. Stand-ins replace ssh, sleep, systemctl, systemd-run, pactl and
# arecord, so the tests need no network, server, laptop or sound hardware. They need bash, python3 (to make socket
# files), script(1) from util-linux (to run a command in a terminal) and pgrep.    Run: tests/run.sh
set -u
ROOT=$(cd "$(dirname "$0")/.." && pwd)
MT=$ROOT/bin/mic-tunnel
MTS=$ROOT/bin/mic-tunnel-server
T=$(mktemp -d)
trap 'exec 9>&- 2>/dev/null; rm -rf "$T"' EXIT
LRT=$T/laptop-rt SRT=$T/server-rt U=$T/cfg/systemd/user/mic-tunnel.service
export T_LOG=$T/log FAKE_SERVER_RT=$SRT FAKE_PACTL_OUT=$T/pactl.out FAKE_AUDIO=$T/audio.raw FAKE_FWD_IN=$T/fwd.in
export REAL_SLEEP=$(command -v sleep)
# The options mic-tunnel gives every ssh call.
O="-a -x -o PermitLocalCommand=no -o ControlMaster=no -o ControlPath=none -o RemoteCommand=none -o RequestTTY=no -o ConnectTimeout=10 -o ServerAliveInterval=5 -o ServerAliveCountMax=3"
three=$'.\n.\n.'   # three heartbeat lines
Q="'"
pass=0 fail=0 skipped=0 out= rc=0

ok() {   # ok <name> <condition>: the condition is evaluated here, after the command under test ran
    if eval "$2"; then
        pass=$((pass + 1)); echo "ok   $1"
    else
        fail=$((fail + 1)); echo "FAIL $1"; sed 's/^/     | /' <<<"$out"
    fi
}
skip() { skipped=$((skipped + 1)); echo "skip $1"; }
has() { grep -qF -- "$2" <<<"$1"; }
logged() { grep -qxF -- "$1" "$T_LOG" 2>/dev/null; }   # the stand-ins logged exactly this line
mksock() {   # make a unix socket file; it is bound by its short name, so long temporary paths are fine
    mkdir -p "${1%/*}" && python3 -c 'import os, socket, sys
os.chdir(sys.argv[1]); socket.socket(socket.AF_UNIX).bind(sys.argv[2])' "${1%/*}" "${1##*/}"
}
other_watchdog() {   # a stand-in for another tunnel's watchdog on the server (what the busy check's pgrep looks for)
    sh -c 'T=$1; S=$2; "$REAL_SLEEP" 30; exit 0' mic-tunnel "$1.new1" "$1" >/dev/null 2>&1 & other=$!
}
stop_other() { pkill -P "$other" 2>/dev/null; kill "$other" 2>/dev/null; wait "$other" 2>/dev/null; }
ENV=(env -u SSH_CONNECTION -u PULSE_SERVER PATH="$T/bin:$PATH" HOME="$T/home" XDG_RUNTIME_DIR="$LRT" XDG_CONFIG_HOME="$T/cfg")
run() {   # run <command...> with the stand-ins and a scratch environment; stdin is not a terminal
    out=$("${ENV[@]}" "$@" </dev/null 2>&1); rc=$?
}
tty_run() {   # the same, in a terminal
    out=$(script -qec "$(printf '%q ' "${ENV[@]}" "$@")" /dev/null 2>&1); rc=$?; out=${out//$'\r'/}
}

mkdir -p "$T/bin" "$T/home" "$SRT"
cat > "$T/bin/ssh" <<'EOF'
#!/usr/bin/env bash
if [[ $1 == -G ]]; then   # ssh -G: print the effective config; a real one always prints lines like these four
    printf '%s\n' "clearallforwardings no" "exitonforwardfailure no" "forwardagent no" "forwardx11 no" ${FAKE_SSH_G:+"$FAKE_SSH_G"}
    exit 0
fi
echo "ssh $*" >> "$T_LOG"
if [[ " $* " == *" down "* ]]; then echo "ssh: connect to host down: Connection refused" >&2; exit 255; fi
if [[ " $* " == *" denied "* ]]; then echo "user@denied: Permission denied (publickey)." >&2; exit 255; fi
if [[ " $* " == *" sh -s "* ]]; then   # mic-tunnel's prepare step: run its script here, in the "server's" runtime dir
    [[ -z ${FAKE_MOTD:-} ]] || echo "$FAKE_MOTD"
    XDG_RUNTIME_DIR=$FAKE_SERVER_RT sh -s "${@: -1}"
    [[ -z ${FAKE_MOTD_AFTER:-} ]] || echo "$FAKE_MOTD_AFTER"
    exit 0
fi
if [[ " $* " == *" -R "* ]]; then   # the forward: keep the lines it reads; like real ssh, it may outlive the session
    timeout 2 head -n "${FAKE_FWD_LINES:-1}" > "$FAKE_FWD_IN"
    if [[ -n ${FAKE_SSH_LINGER:-} ]]; then exec 1>&-; exec "$REAL_SLEEP" 30; fi
fi
exit 0
EOF
cat > "$T/bin/sleep" <<'EOF'
#!/usr/bin/env bash
echo "sleep $*" >> "$T_LOG"   # mic-tunnel's waits (heartbeat, retry wait) are logged, not waited for
exec "$REAL_SLEEP" 0.05
EOF
cat > "$T/bin/systemctl" <<'EOF'
#!/usr/bin/env bash
[[ $* != "--user show-environment" ]] || exit "${FAKE_SYSTEMD_RC:-0}"
echo "systemctl $*" >> "$T_LOG"
exit "${FAKE_SYSTEMCTL_RC:-0}"
EOF
cat > "$T/bin/systemd-run" <<'EOF'
#!/usr/bin/env bash
echo "systemd-run $*" >> "$T_LOG"
exit "${FAKE_SYSTEMD_RUN_RC:-0}"
EOF
cat > "$T/bin/pactl" <<'EOF'
#!/usr/bin/env bash
echo "pactl $*" >> "$T_LOG"
[[ -z ${PULSE_SERVER:-} ]] || echo "pactl PULSE_SERVER=$PULSE_SERVER" >> "$T_LOG"
[[ -z ${FAKE_PACTL_HANG:-} ]] || exec "$REAL_SLEEP" 20   # a tunnel whose laptop sleeps: nothing answers
if [[ -n ${FAKE_PACTL_RC:-} ]]; then [[ -z ${FAKE_PACTL_ERR:-} ]] || echo "$FAKE_PACTL_ERR" >&2; exit "$FAKE_PACTL_RC"; fi
[[ -s $FAKE_PACTL_OUT ]] || { echo "Connection failure: Connection refused" >&2; exit 1; }
# Like the real pactl, it translates the labels unless the locale is C.
case ${LC_ALL:-${LC_MESSAGES:-${LANG:-C}}} in
C | POSIX) cat "$FAKE_PACTL_OUT" ;;
*) sed 's/^Server String:/서버 이름:/; s/^Host Name:/호스트 이름:/; s/^Default Source:/기본 소스:/' "$FAKE_PACTL_OUT" ;;
esac
EOF
cat > "$T/bin/arecord" <<'EOF'
#!/usr/bin/env bash
echo "arecord $*" >> "$T_LOG"
cat "$FAKE_AUDIO"
EOF
chmod +x "$T/bin/"*

echo "mic-tunnel (laptop side)"
mksock "$LRT/pulse/native"

run "$MT"
ok "no host: prints usage, exit 2" '[[ $rc == 2 ]] && has "$out" "usage:"'
run "$MT" --help
ok "--help shows the commands" '[[ $rc == 0 ]] && has "$out" "mic-tunnel --install <ssh-host>"'
run env SSH_CONNECTION="10.0.0.1 50000 10.0.0.2 22" "$MT" myserver
ok "refuses to run inside an SSH session (exit 3: the service does not retry)" '[[ $rc == 3 ]] && has "$out" "not inside an SSH session"'
run "$MT" "bad host"
ok "rejects a host name with a space" '[[ $rc == 2 ]]'
run "$MT" -oProxyCommand=x
ok "rejects an unknown option, so nothing reaches ssh as an option" '[[ $rc == 2 ]]'
rm -f "$T_LOG"; : > "$SRT/mic.sock"
run "$MT" myserver --dry-run
ok "an option after the host is rejected, not ignored" '[[ $rc == 2 && ! -e $T_LOG && -e $SRT/mic.sock ]]'
rm -f "$SRT/mic.sock"
run "$MT" --uninstall myserver
ok "--uninstall takes no host" '[[ $rc == 2 ]]'
for h in user@my-server.example.com 10.0.0.5 my_host-1; do
    run "$MT" --dry-run "$h"
    ok "accepts the ssh host $h" '[[ $rc == 0 ]] && has "$out" " $h sh -c "'
done
run "$MT" --install $'myserver\nExecStartPre=/bin/false'
ok "a host containing a newline is rejected, and no unit is written" '[[ $rc == 2 && ! -e $U ]]'

run "$MT" --dry-run myserver
ok "dry run: finds the per-user sound server" '[[ $rc == 0 ]] && has "$out" "sound server: $LRT/pulse/native"'
ok "dry run without a terminal: ssh never prompts (BatchMode)" 'has "$out" "would run: ssh $O -o BatchMode=yes -o ExitOnForwardFailure=yes -R "'
ok "dry run contacts nothing" '[[ ! -e $T_LOG ]]'
mksock "$T/other/pulse.sock"; : > "$T/other/not-a-socket"
run env PULSE_SERVER="unix:$T/other/pulse.sock" "$MT" --dry-run myserver
ok "an explicit unix: PULSE_SERVER wins" 'has "$out" "sound server: $T/other/pulse.sock"'
run env PULSE_SERVER=tcp:127.0.0.1:4713 "$MT" --dry-run myserver
ok "a tcp: PULSE_SERVER is skipped" 'has "$out" "sound server: $LRT/pulse/native"'
run env PULSE_SERVER="unix:$T/other/not-a-socket" "$MT" --dry-run myserver
ok "a PULSE_SERVER that is not a socket is skipped" 'has "$out" "sound server: $LRT/pulse/native"'
if [[ -e /mnt/wslg/PulseServer ]]; then skip "no sound server (this machine has WSLg's)"; else
    run env XDG_RUNTIME_DIR="$T/empty" "$MT" --dry-run myserver
    ok "no sound server: clear error, exit 1" '[[ $rc == 1 ]] && has "$out" "no sound server found"'
fi
tty_run "$MT" --dry-run myserver
ok "dry run in a terminal: ssh may ask for a password (no BatchMode)" \
   '[[ $rc == 0 ]] && ! has "$out" "BatchMode" && has "$out" "would run: ssh $O -o ExitOnForwardFailure=yes -R "'
for f in "localforward [127.0.0.1]:8888 [localhost]:8888" "remoteforward 9999 [localhost]:22" "dynamicforward 1080"; do
    run env FAKE_SSH_G="$f" "$MT" myserver
    ok "a ${f%% *} for the host in ~/.ssh/config: refuses before connecting (exit 3)" '[[ $rc == 3 && ! -e $T_LOG ]] && has "$out" "port forwards"'
done

mksock "$SRT/mic.sock"   # a socket left by an earlier tunnel that died
run env FAKE_FWD_LINES=3 "$MT" myserver
ok "run: asks the server with sh -s (waiting while another tunnel is connected), with BatchMode" \
   'logged "ssh $O -o BatchMode=yes myserver sh -s wait"'
fwd=$(grep -F -- " -R " "$T_LOG" 2>/dev/null); new=$(sed -nE 's/.* -R ([^:]+):.*/\1/p' <<<"$fwd")
ok "run: forwards a new socket name on the server to the laptop's sound server" \
   '[[ $new =~ ^$SRT/mic\.sock\.new[0-9]+$ && $fwd == "ssh $O -o BatchMode=yes -o ExitOnForwardFailure=yes -R $new:$LRT/pulse/native myserver sh -c $Q"* ]]'
ok "run: the watchdog gets the new name and mic.sock, to rename one onto the other" '[[ $fwd == *"$Q mic-tunnel $new $SRT/mic.sock" ]]'
ok "run: nothing is removed before the forward (the watchdog replaces the old socket)" '[[ -S $SRT/mic.sock ]]'
ok "run: the forward's input is the heartbeat, a line '.' every 5 s" '[[ $(<"$FAKE_FWD_IN") == "$three" ]] && logged "sleep 5"'
ok "run: exit 0 when ssh ends normally" '[[ $rc == 0 ]]'
rm -f "$T_LOG" "$FAKE_FWD_IN"
tty_run env FAKE_FWD_LINES=3 "$MT" myserver
ok "run in a terminal: no BatchMode on either ssh call (password prompts work), and it may take over" \
   'logged "ssh $O myserver sh -s take" && grep -qF -- "ssh $O -o ExitOnForwardFailure=yes -R " "$T_LOG"'
ok "run in a terminal: the forward's input is still the heartbeat, not the terminal" '[[ $(<"$FAKE_FWD_IN") == "$three" ]]'
rm -f "$T_LOG"
run env FAKE_MOTD="Welcome to myserver" "$MT" myserver
ok "a login message printed before the path is ignored" 'grep -qF -- " mic-tunnel $SRT/mic.sock.new" "$T_LOG"'
rm -f "$T_LOG"
run env FAKE_MOTD_AFTER="Have a nice day" "$MT" myserver
ok "a reply that is not a socket path stops before forwarding" \
   '[[ $rc == 1 ]] && has "$out" "could not prepare the socket" && ! grep -q " -R " "$T_LOG"'
rm -f "$T_LOG"
run env FAKE_SERVER_RT="$T/server rt" "$MT" myserver
ok "a socket path with a space (it would reach the server's shell unquoted) stops before forwarding" \
   '[[ $rc == 1 ]] && has "$out" "could not prepare the socket" && ! grep -q " -R " "$T_LOG"'
rm -f "$SRT/mic.sock" "$T_LOG"; : > "$SRT/mic.sock"
run "$MT" myserver
ok "a file at mic.sock that is not a socket is left alone, and nothing is forwarded" \
   '[[ $rc == 1 && -f $SRT/mic.sock ]] && has "$out" "could not prepare the socket" && ! grep -q " -R " "$T_LOG"'
rm -f "$SRT/mic.sock" "$T_LOG"; mkdir -p "$SRT/mic.sock/x"
run "$MT" myserver
ok "a directory at mic.sock is left alone, and nothing is forwarded" \
   '[[ $rc == 1 && -d $SRT/mic.sock ]] && has "$out" "could not prepare the socket" && ! grep -q " -R " "$T_LOG"'
rm -rf "$SRT/mic.sock"

echo "one computer at a time"
rm -f "$T_LOG"; mksock "$SRT/mic.sock"
printf 'Server String: unix:%s\n' "$SRT/mic.sock" > "$FAKE_PACTL_OUT"   # another tunnel answers on the socket
run "$MT" myserver
ok "background, another tunnel answers on the socket: waits 30 s, and leaves the socket alone" \
   '[[ $rc == 1 && -S $SRT/mic.sock ]] && has "$out" "another mic-tunnel holds the microphone" && logged "sleep 30" && ! grep -q " -R " "$T_LOG"'
ok "the probe asks the tunnel's socket itself, not client.conf's list" 'logged "pactl PULSE_SERVER=unix:$SRT/mic.sock"'
rm -f "$T_LOG"
tty_run "$MT" myserver
ok "in a terminal, another tunnel answers on the socket: takes the microphone over without asking" \
   '[[ $rc == 0 && -S $SRT/mic.sock ]] && grep -qF -- " -R $SRT/mic.sock.new" "$T_LOG" && ! grep -q "^pactl" "$T_LOG"'
rm -f "$T_LOG"; other_watchdog "$SRT/mic.sock"   # as in real use: its watchdog runs, and its socket answers
tty_run "$MT" myserver
stop_other
ok "in a terminal, another tunnel is connected (its watchdog runs, its socket answers): takes the microphone over" \
   '[[ $rc == 0 ]] && grep -qF -- " -R $SRT/mic.sock.new" "$T_LOG"'
: > "$FAKE_PACTL_OUT"; rm -f "$T_LOG"
other_watchdog "$SRT/mic.sock"   # another tunnel's watchdog runs; pactl cannot tell (it fails)
run "$MT" myserver
stop_other
ok "background, another tunnel's watchdog runs: waits even when pactl cannot tell" \
   '[[ $rc == 1 && -S $SRT/mic.sock ]] && has "$out" "another mic-tunnel holds the microphone" && ! grep -q " -R " "$T_LOG"'
sh -c '"$REAL_SLEEP" 30; exit 0' mic-tunnel x "$SRT/mic.sock" >/dev/null 2>&1 & other=$!   # not a watchdog; same ending
rm -f "$T_LOG"
run "$MT" myserver
stop_other
ok "only a real watchdog counts as another tunnel, not any process whose command line ends with the path" \
   '[[ $rc == 0 ]] && grep -qF -- " -R $SRT/mic.sock.new" "$T_LOG"'
rm -f "$T_LOG"; begin=$SECONDS
run env FAKE_PACTL_HANG=1 "$MT" myserver
ok "a socket whose tunnel hangs (laptop asleep) is taken over after 3 s, not waited on" \
   '[[ $rc == 0 ]] && (( SECONDS - begin < 6 )) && grep -qF -- " -R $SRT/mic.sock.new" "$T_LOG"'
rm -f "$T_LOG"
run "$MT" myserver
ok "a socket nobody answers on is taken over" '[[ $rc == 0 ]] && grep -qF -- " -R $SRT/mic.sock.new" "$T_LOG"'
rm -f "$SRT/mic.sock"

echo "failures and the end of a session"
rm -f "$T_LOG"
run "$MT" down
ok "server unreachable: clear error, exit 1, no forward, and no wait (systemd tries again in 5 s)" \
   '[[ $rc == 1 ]] && has "$out" "could not prepare the socket on down" && ! grep -q " -R " "$T_LOG" && ! grep -q "^sleep [1-9][0-9]" "$T_LOG"'
rm -f "$T_LOG"
run "$MT" denied
ok "background, the server refuses the login: shows ssh's error, waits 5 minutes before the next try" \
   '[[ $rc == 1 ]] && has "$out" "Permission denied" && has "$out" "refused the login" && logged "sleep 300"'
rm -f "$T_LOG"
tty_run "$MT" denied
ok "in a terminal, the server refuses the login: stops at once" '[[ $rc == 1 ]] && has "$out" "Permission denied" && ! grep -q "^sleep 300" "$T_LOG"'
rm -f "$T_LOG"; begin=$SECONDS
run env FAKE_SSH_LINGER=1 timeout 10 "$MT" myserver
ok "ssh is stopped when the session ends, even if it would keep running for an open connection" \
   '[[ $rc == 143 ]] && (( SECONDS - begin < 5 ))'
ok "the heartbeat: a line every 5 s; ssh is stopped after a gap of 15 s between lines (the watchdog's timeout)" \
   'grep -qF "while s=\$SECONDS; echo .; do sleep 5; (( SECONDS - s < 15 )) || kill \$\$; done" "$MT"'

echo "the watchdog that mic-tunnel runs on the server"
out=
WATCH=$(sed -n "s/^WATCH='\(.*\)'\$/\1/p" "$MT")
W1=${WATCH//timeout 15/timeout 1}
ok "the watchdog script is found in mic-tunnel" '[[ -n $WATCH ]]'
ok "it waits 15 s for a line (3 heartbeats); the tests below use 1 s" '[[ $WATCH == *"timeout 15 head -n 1 "* && $W1 != "$WATCH" ]]'
W=$T/wd; mkdir -p "$W"; mkfifo "$W/fifo"
start_watchdog() {   # start_watchdog <script> <new socket> <socket>: it reads lines from the fifo, which fd 9 holds open
    sh -c "$1" mic-tunnel "$2" "$3" <"$W/fifo" & wpid=$!
    exec 9>"$W/fifo"
    local i   # wait until it runs `timeout`: by then it has renamed the socket and read its identity
    for ((i = 0; i < 500; i++)); do pgrep -P "$wpid" timeout >/dev/null && return 0; "$REAL_SLEEP" 0.01; done
    kill "$wpid" 2>/dev/null; exec 9>/dev/null; out="the watchdog never started reading; stopped it after 5 s"   # fail, do not hang
}
mksock "$W/a.new"; mksock "$W/a.sock"; ino=$(stat -c %i "$W/a.new")
start_watchdog "$WATCH" "$W/a.new" "$W/a.sock"
ok "it renames the new socket onto mic.sock, replacing an old one in one step" '[[ ! -e $W/a.new && $(stat -c %i "$W/a.sock") == "$ino" ]]'
exec 9>&-; wait "$wpid"
ok "the connection ends: it deletes its socket" '[[ ! -e $W/a.sock ]]'
mksock "$W/b.new"; start_watchdog "$WATCH" "$W/b.new" "$W/b.sock"
rm "$W/b.sock"; mksock "$W/b.sock"   # another tunnel's socket takes its place
exec 9>&-; wait "$wpid"
ok "the connection ends after its socket was replaced: it leaves the new socket" '[[ -S $W/b.sock ]]'
mksock "$W/c.new"; start_watchdog "$W1" "$W/c.new" "$W/c.sock"
wait "$wpid"; exec 9>&-
ok "no line within the timeout: it deletes its socket" '[[ ! -e $W/c.sock ]]'
mksock "$W/d.new"; start_watchdog "$W1" "$W/d.new" "$W/d.sock"; alive=yes
for _ in {1..10}; do   # 2 s of lines, against a 1 s timeout
    echo . >&9; { [[ -S $W/d.sock ]] && kill -0 "$wpid" 2>/dev/null; } || alive=no; "$REAL_SLEEP" 0.2
done
exec 9>&-; wait "$wpid"
ok "lines keep the tunnel open past the timeout; when they end, it deletes its socket" '[[ $alive == yes && ! -e $W/d.sock ]]'
mksock "$W/e.new"; start_watchdog "$WATCH" "$W/e.new" "$W/e.sock"
begin=$SECONDS; rm "$W/e.sock"; echo . >&9
wait "$wpid"; exec 9>&-
ok "its socket was deleted: it ends at the next line instead of waiting" '(( SECONDS - begin < 5 ))'
mksock "$W/f.new"; start_watchdog "$WATCH" "$W/f.new" "$W/f.sock"
rm "$W/f.sock"; mksock "$W/f.sock"; begin=$SECONDS; echo . >&9   # another tunnel's socket took its place
wait "$wpid"; exec 9>&-
ok "its socket was replaced: it ends at the next line and leaves the new socket" '(( SECONDS - begin < 5 )) && [[ -S $W/f.sock ]]'
mksock "$W/g.new"; start_watchdog "$WATCH" "$W/g.new" "$W/g.sock"
"$REAL_SLEEP" 0.05; chmod 600 "$W/g.sock"   # same inode number, new change time: like a new socket with the old number
begin=$SECONDS; echo . >&9
wait "$wpid"; exec 9>&-
ok "same inode number but a new change time is not its socket: it ends and leaves it" '(( SECONDS - begin < 5 )) && [[ -S $W/g.sock ]]'
begin=$SECONDS
timeout 5 sh -c "$WATCH" mic-tunnel "$W/missing.new" "$W/h.sock" </dev/null 2>/dev/null; wrc=$?
ok "no new socket when it starts: it stops at once with an error" '[[ $wrc == 1 && ! -e $W/h.sock ]] && (( SECONDS - begin < 3 ))'
mksock "$W/i.new"; mkdir -p "$W/i.sock"
timeout 5 sh -c "$WATCH" mic-tunnel "$W/i.new" "$W/i.sock" </dev/null 2>/dev/null; wrc=$?
ok "a directory where mic.sock should be: it stops with an error and leaves both alone" '[[ $wrc == 1 && -d $W/i.sock && -S $W/i.new ]]'

echo "mic-tunnel --install / --uninstall"
rm -f "$T_LOG"
run env FAKE_SYSTEMD_RC=1 "$MT" --install myserver
ok "install without a systemd user session: clear error, no unit" '[[ $rc == 1 && ! -e $U ]] && has "$out" "needs a running systemd user session"'
run env FAKE_SSH_G="remoteforward 9999 [localhost]:22" "$MT" --install myserver
ok "install refuses a host with port forwards too, and writes no unit" '[[ $rc == 3 && ! -e $U ]] && has "$out" "port forwards"'
run env FAKE_SYSTEMD_RUN_RC=255 "$MT" --install myserver
ok "install when the background check fails: clear error, no unit, nothing enabled" \
   '[[ $rc == 1 && ! -e $U ]] && has "$out" "could not use myserver" && ! grep -q "^systemctl" "$T_LOG"'
check=$(grep "^systemd-run" "$T_LOG")
ok "install checks login and socket forwarding the way the service runs, and leaves no failed unit" \
   '[[ $check == "systemd-run --user --wait --pipe --quiet --collect ssh $O "* && $check == *"-o BatchMode=yes -o ExitOnForwardFailure=yes -R /tmp/mic-tunnel-check."* ]] &&
    [[ $check =~ \.sock:$LRT/pulse/native\ myserver\ rm\ -f\ /tmp/mic-tunnel-check\.[0-9]+\.sock$ ]] &&
    [[ $check =~ \ -R\ ([^:]+):.*\ rm\ -f\ ([^ ]+)$ && ${BASH_REMATCH[1]} == "${BASH_REMATCH[2]}" ]]'
rm -f "$T_LOG"
tty_run env FAKE_SYSTEMD_RUN_RC=255 "$MT" --install myserver
ok "install in a terminal: the check still never prompts (BatchMode) and uses the tunnel's options" \
   'grep -qF -- "systemd-run --user --wait --pipe --quiet --collect ssh $O -o BatchMode=yes -o ExitOnForwardFailure=yes -R /tmp/mic-tunnel-check." "$T_LOG"'
rm -f "$T_LOG"
run "$MT" --install myserver
ok "install: the service runs this script, by full path, for the host" 'grep -qxF "ExecStart=\"$(readlink -f "$MT")\" myserver" "$U"'
ok "install: the service restarts 5 s after it ends, except after a problem retrying cannot fix (exit 3)" \
   'grep -qx "Restart=always" "$U" && grep -qx "RestartSec=5" "$U" && grep -qx "RestartPreventExitStatus=3" "$U"'
expected=$(printf '%s\n' "systemctl --user daemon-reload" "systemctl --user enable mic-tunnel.service" "systemctl --user restart mic-tunnel.service")
ok "install: daemon-reload, enable, restart, in that order" '[[ $(grep "^systemctl" "$T_LOG") == "$expected" ]]'
if ! command -v systemd-analyze >/dev/null; then skip "systemd accepts the unit file (no systemd-analyze here)"; else
    out=$(systemd-analyze verify --user "$U" 2>&1); rc=$?
    if [[ $rc != 0 && $out == *"Failed to"* && $out != *mic-tunnel.service* ]]; then
        skip "systemd accepts the unit file (systemd-analyze cannot run here)"
    else
        ok "install: systemd accepts the unit file" '[[ $rc == 0 ]] && ! has "$out" "mic-tunnel.service"'
    fi
fi
rm -f "$U"
out=$(cd "$ROOT/bin" && "${ENV[@]}" ./mic-tunnel --install myserver </dev/null 2>&1)
ok "install started by a relative path still writes an absolute ExecStart" 'grep -qxF "ExecStart=\"$(readlink -f "$MT")\" myserver" "$U"'
rm -f "$T_LOG"
run env FAKE_SYSTEMCTL_RC=1 "$MT" --uninstall
ok "uninstall: disables the service and removes the unit, even when systemctl fails" \
   '[[ $rc == 0 && ! -e $U ]] && has "$out" "Removed" && logged "systemctl --user disable --now mic-tunnel.service"'

echo "mic-tunnel-server (server side)"
srv() { run env XDG_RUNTIME_DIR="$SRT" HOME="$T/${SH:-shome}" XDG_CONFIG_HOME="$T/elsewhere" "$MTS" "$@"; }
last() { sed -nE "s/^[[:space:]]*$1[[:space:]]*=[[:space:]]*//p" "$2" | tail -n 1; }   # libpulse uses a key's last line
C=$T/shome/.config/pulse/client.conf
rm -f "$SRT/mic.sock"; : > "$FAKE_PACTL_OUT"

srv --check
ok "check before setup: says to run --setup" '[[ $rc == 1 ]] && has "$out" "--setup"'
srv --setup
ok "setup writes ~/.config/pulse/client.conf, the file PulseAudio reads, whatever XDG_CONFIG_HOME is" \
   '[[ $rc == 0 && -f $C && ! -e $T/elsewhere/pulse/client.conf ]]'
ok "setup: the tunnel socket first, this machine's sound server second" \
   'grep -qxF "default-server = unix:$SRT/mic.sock unix:$SRT/pulse/native" "$C"'
ok "setup: shared memory off" 'grep -qx "enable-shm = no" "$C" && grep -qx "enable-memfd = no" "$C"'
ok "setup: no ~/.pulse warning when there is no ~/.pulse/client.conf" '! has "$out" ".pulse/client.conf"'
srv --setup
ok "setup twice: no backup of its own file" '[[ $rc == 0 && ! -e $C.before-mic-tunnel ]]'
cp "$C" "$T/c.once"; srv --setup
ok "setup a third time changes nothing (its comments do not pile up)" '[[ $rc == 0 ]] && cmp -s "$T/c.once" "$C"'
echo "cookie-file = /home/me/laptop-cookie" >> "$C"
srv --setup
ok "setup again keeps a setting added to its file (cookie-file), once" \
   '[[ $rc == 0 && $(grep -c "^default-server" "$C") == 1 ]] && grep -qxF "cookie-file = /home/me/laptop-cookie" "$C"'
C2=$T/shome2/.config/pulse/client.conf
mkdir -p "${C2%/*}"
printf '%s\n' "autospawn = no" "default-server = tcp:somewhere" "  enable-shm=yes" "enable-memfd = yes" \
    "default-source = alsa_input.server-mic" "default-sink = alsa_output.server-speakers" "disable-shm = no" > "$T/orig2"
cp "$T/orig2" "$C2"
SH=shome2 srv --setup
ok "setup with an existing client.conf: keeps it as a backup" 'cmp -s "$T/orig2" "$C2.before-mic-tunnel"'
ok "setup carries other settings over, before its own" \
   '[[ $(grep -n "^autospawn = no$" "$C2" | cut -d: -f1) -lt $(grep -n "^default-server" "$C2" | cut -d: -f1) ]]'
ok "setup drops settings that would break the tunnel: default-server, default-source, default-sink, disable-shm" \
   '! grep -qE "tcp:somewhere|default-source|default-sink|disable-shm" "$C2" && grep -q "Written by mic-tunnel-server" "$C2"'
ok "no carried-over line overrides the three settings it writes (libpulse uses the last one)" \
   '[[ $(last enable-shm "$C2") == no && $(last enable-memfd "$C2") == no && $(last default-server "$C2") == "unix:$SRT/mic.sock unix:$SRT/pulse/native" ]]'
SH=shome2 srv --uninstall
ok "uninstall puts the earlier client.conf back" 'cmp -s "$T/orig2" "$C2" && [[ ! -e $C2.before-mic-tunnel ]]'
SH=shome2 srv --uninstall
ok "uninstall leaves a client.conf it did not write alone" 'cmp -s "$T/orig2" "$C2" && has "$out" "left as it is"'
C3=$T/shome3/.config/pulse/client.conf
mkdir -p "${C3%/*}"; echo mine > "$C3"; echo older > "$C3.before-mic-tunnel"
SH=shome3 srv --setup
ok "setup refuses when client.conf and the backup both exist, and changes neither" \
   '[[ $rc == 1 ]] && has "$out" "both" && [[ $(cat "$C3") == mine && $(cat "$C3.before-mic-tunnel") == older ]]'
C4=$T/shome4/.config/pulse/client.conf
mkdir -p "${C4%/*}"; echo "autospawn = no" > "$C4"
SH=shome4 srv --setup; SH=shome4 srv --setup
ok "setup again after it made a backup: succeeds and keeps the backup" \
   '[[ $rc == 0 && $(cat "$C4.before-mic-tunnel") == "autospawn = no" ]] && grep -q "Written by mic-tunnel-server" "$C4"'
mkdir -p "$T/shome7/.config/pulse" "$T/dotfiles"; echo "autospawn = no" > "$T/dotfiles/client.conf"
ln -s "$T/dotfiles/client.conf" "$T/shome7/.config/pulse/client.conf"
SH=shome7 srv --setup
ok "setup with a symlinked client.conf: keeps the link itself as the backup" \
   '[[ -L $T/shome7/.config/pulse/client.conf.before-mic-tunnel && ! -L $T/shome7/.config/pulse/client.conf ]]'
SH=shome7 srv --uninstall
ok "uninstall puts the symlink back, and its target is untouched" \
   '[[ $(readlink "$T/shome7/.config/pulse/client.conf") == "$T/dotfiles/client.conf" && $(cat "$T/dotfiles/client.conf") == "autospawn = no" ]]'
SH=shome7 srv --setup; rm "$T/dotfiles/client.conf"   # the link's target goes away while set up
SH=shome7 srv --uninstall
ok "uninstall puts back even a symlink whose target is gone" \
   '[[ -L $T/shome7/.config/pulse/client.conf && ! -e $T/shome7/.config/pulse/client.conf.before-mic-tunnel ]]'
mkdir -p "$T/shome8/.config/pulse"; echo "x = y" > "$T/shome8/.config/pulse/client.conf"
ln -s "$T/nowhere" "$T/shome8/.config/pulse/client.conf.before-mic-tunnel"
SH=shome8 srv --setup
ok "setup refuses when the backup is a symlink whose target is gone, and changes nothing" \
   '[[ $rc == 1 ]] && has "$out" "both" && [[ $(cat "$T/shome8/.config/pulse/client.conf") == "x = y" ]]'
mkdir -p "$T/shome9"; printf 'pcm.!default pulse\nctl.!default pulse\n' > "$T/shome9/.asoundrc"
SH=shome9 srv --setup
ok "setup: ~/.asoundrc already sends ALSA's default device to PulseAudio, so no warning about it" \
   '[[ $rc == 0 ]] && ! has "$out" "PipeWire" && ! has "$out" "nothing sends"'
mkdir -p "$T/shome5/.pulse"; echo "x = y" > "$T/shome5/.pulse/client.conf"
SH=shome5 srv --setup
ok "setup warns that ~/.pulse/client.conf would hide its file" 'has "$out" ".pulse/client.conf instead of"'
SH=shome6 srv --uninstall
ok "uninstall with nothing set up says so" '[[ $rc == 0 ]] && has "$out" "Nothing to remove"'

printf 'Server String: unix:%s\nHost Name: laptop1\nDefault Source: mic1\n' "$SRT/mic.sock" > "$FAKE_PACTL_OUT"
rm -f "$T_LOG"
srv --check
ok "check: names the connected laptop and its microphone" \
   '[[ $rc == 0 ]] && has "$out" "Laptop connected: laptop1 · microphone: mic1" && logged "pactl info"'
run env XDG_RUNTIME_DIR="$SRT" HOME="$T/shome" LC_ALL=ko_KR.UTF-8 "$MTS" --check
ok "check works under a non-English locale" '[[ $rc == 0 ]] && has "$out" "Laptop connected: laptop1"'
printf '\x2c\x01\x70\xfe\x00\x00' > "$FAKE_AUDIO"   # three samples: 300, -400, 0
rm -f "$T_LOG"
srv --check --level
ok "level: peak = the largest magnitude, rms = root mean square" '[[ $rc == 0 ]] && has "$out" "peak 400 of 32768, rms 288.7"'
ok "level: records 2 s of 16 kHz mono S16_LE raw from ALSA's default device" \
   'logged "arecord -q -D default -f S16_LE -r 16000 -c 1 -d 2 -t raw"'
head -c 64000 /dev/zero > "$FAKE_AUDIO"   # 2 s of silence at 16 kHz
srv --check --level
ok "level: 2 s of zeros is 2.0 s of silence" '[[ $rc == 0 ]] && has "$out" "Got 2.0 s of audio: peak 0 of 32768, rms 0.0 (all silence"'
: > "$FAKE_AUDIO"
srv --check --level
ok "level: nothing recorded is an error" '[[ $rc == 1 ]] && has "$out" "No audio arrived"'
printf 'Server String: unix:%s\nHost Name: server1\n' "$SRT/pulse/native" > "$FAKE_PACTL_OUT"
rm -f "$T_LOG"
srv --check --level
ok "only this machine's own sound server answers (as pactl prints it): no laptop, nothing recorded" \
   '[[ $rc == 1 ]] && has "$out" "no laptop connected" && ! grep -q "^arecord" "$T_LOG"'
mksock "$SRT/mic.sock"   # a dead tunnel socket: libpulse skipped it, and this machine's own server answered
srv --check
ok "a dead tunnel socket, and this machine's own server answered instead: connecting through the tunnel failed" \
   '[[ $rc == 1 ]] && has "$out" "connecting through it failed" && ! has "$out" "Laptop connected"'
rm -f "$SRT/mic.sock"; : > "$FAKE_PACTL_OUT"
srv --check
ok "pactl fails and there is no tunnel socket: no laptop connected" '[[ $rc == 1 ]] && has "$out" "no laptop connected"'
mksock "$SRT/mic.sock"
run env XDG_RUNTIME_DIR="$SRT" HOME="$T/shome" FAKE_PACTL_RC=124 "$MTS" --check
ok "the tunnel socket exists but nothing answers in time: the laptop does not answer" '[[ $rc == 1 ]] && has "$out" "does not answer"'
run env XDG_RUNTIME_DIR="$SRT" HOME="$T/shome" FAKE_PACTL_RC=1 FAKE_PACTL_ERR="Connection failure: Protocol error" "$MTS" --check
ok "the tunnel socket exists but connecting fails: shows pactl's error" '[[ $rc == 1 ]] && has "$out" "Protocol error"'
rm -f "$SRT/mic.sock"
srv
ok "no option means --check" '[[ $rc == 1 ]] && has "$out" "no laptop connected"'
srv --bogus
ok "unknown option: usage, exit 2" '[[ $rc == 2 ]] && has "$out" "usage:"'
srv --check --levle
ok "a misspelled second option is rejected, not ignored" '[[ $rc == 2 ]]'
srv --check --level extra
ok "a third argument is rejected" '[[ $rc == 2 ]]'

echo "$pass passed, $fail failed, $skipped skipped"
[[ $fail == 0 ]]
