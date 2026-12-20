#!/usr/bin/env bash
# Tests for bin/mic-tunnel and bin/mic-tunnel-server. Stand-ins replace ssh, systemctl, systemd-run, pactl and
# arecord, so the tests need no network, server, laptop or sound hardware. They need bash, python3 (to make socket
# files), script(1) from util-linux (to run a command in a terminal) and pgrep.    Run: tests/run.sh
set -u
ROOT=$(cd "$(dirname "$0")/.." && pwd)
MT=$ROOT/bin/mic-tunnel
MTS=$ROOT/bin/mic-tunnel-server
T=$(mktemp -d)
trap 'exec 9>&- 2>/dev/null; rm -rf "$T"' EXIT
LRT=$T/laptop-rt SRT=$T/server-rt U=$T/cfg/systemd/user/mic-tunnel.service
export T_LOG=$T/log FAKE_SERVER_RT=$SRT FAKE_PACTL_OUT=$T/pactl.out FAKE_AUDIO=$T/audio.raw
# The options mic-tunnel gives every ssh call.
O="-o ControlMaster=no -o ControlPath=none -o RemoteCommand=none -o RequestTTY=no -o ConnectTimeout=10 -o ServerAliveInterval=5 -o ServerAliveCountMax=3"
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
if [[ $1 == -G ]]; then printf '%s\n' "${FAKE_SSH_G:-}"; exit 0; fi   # ssh -G: print the effective config
echo "ssh $*" >> "$T_LOG"
if [[ " $* " == *" down "* ]]; then echo "ssh: connect to host down: Connection refused" >&2; exit 255; fi
# mic-tunnel's first call runs a script with `sh -s` on the server: run it here, in the "server's" runtime dir.
if [[ " $* " == *" sh -s "* ]]; then
    [[ -z ${FAKE_MOTD:-} ]] || echo "$FAKE_MOTD"
    XDG_RUNTIME_DIR=$FAKE_SERVER_RT sh -s
    [[ -z ${FAKE_MOTD_AFTER:-} ]] || echo "$FAKE_MOTD_AFTER"
fi
exit 0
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
ok "refuses to run inside an SSH session" '[[ $rc == 1 ]] && has "$out" "not inside an SSH session"'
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
run env FAKE_SSH_G="localforward [127.0.0.1]:8888 [localhost]:8888" "$MT" myserver
ok "port forwards for the host in ~/.ssh/config: refuses before connecting" '[[ $rc == 1 && ! -e $T_LOG ]] && has "$out" "port forwards"'

: > "$SRT/mic.sock"   # a file left by an earlier tunnel
run "$MT" myserver
ok "run: asks the server with sh -s, with BatchMode as there is no terminal" 'logged "ssh $O -o BatchMode=yes myserver sh -s"'
ok "run: removes the socket file left by an earlier tunnel" '[[ ! -e $SRT/mic.sock ]]'
fwd=$(grep -F -- " -R " "$T_LOG" 2>/dev/null)
pre="ssh $O -o BatchMode=yes -o ExitOnForwardFailure=yes -R $SRT/mic.sock:$LRT/pulse/native myserver sh -c '"
suf="' mic-tunnel $SRT/mic.sock"
ok "run: forwards the server socket to the laptop's sound server, with the watchdog as the command" \
   '[[ $fwd == "$pre"* && $fwd == *"$suf" ]]'
ok "run: exit 0 when ssh ends normally" '[[ $rc == 0 ]]'
rm -f "$T_LOG"
tty_run "$MT" myserver
ok "run in a terminal: no BatchMode on either ssh call (password prompts work)" \
   'logged "ssh $O myserver sh -s" && grep -qF -- "ssh $O -o ExitOnForwardFailure=yes -R " "$T_LOG"'
rm -f "$T_LOG"
run env FAKE_MOTD="Welcome to myserver" "$MT" myserver
ok "a login message printed before the path is ignored" 'grep -qF -- "-R $SRT/mic.sock:$LRT/pulse/native myserver" "$T_LOG"'
rm -f "$T_LOG"
run env FAKE_MOTD_AFTER="Have a nice day" "$MT" myserver
ok "a reply that is not a socket path stops before forwarding" \
   '[[ $rc == 1 ]] && has "$out" "could not prepare the socket" && ! grep -q " -R " "$T_LOG"'
rm -f "$T_LOG"; mkdir -p "$SRT/mic.sock/x"
run "$MT" myserver
ok "a mic.sock the server cannot remove stops before forwarding" \
   '[[ $rc == 1 ]] && has "$out" "could not prepare the socket" && ! grep -q " -R " "$T_LOG"'
rm -rf "$SRT/mic.sock"
rm -f "$T_LOG"; mksock "$SRT/mic.sock"
printf 'Server String: unix:%s\n' "$SRT/mic.sock" > "$FAKE_PACTL_OUT"   # another tunnel answers on the socket
tty_run "$MT" myserver
ok "another tunnel answers on the socket: stops with a message and leaves it alone" \
   '[[ $rc == 1 && -S $SRT/mic.sock ]] && has "$out" "another mic-tunnel is connected" && ! grep -q " -R " "$T_LOG"'
: > "$FAKE_PACTL_OUT"   # nobody answers: the socket of a tunnel that died
rm -f "$T_LOG"
run "$MT" myserver
ok "a socket nobody answers on is replaced" '[[ $rc == 0 && ! -e $SRT/mic.sock ]] && grep -qF -- " -R $SRT/mic.sock:" "$T_LOG"'
rm -f "$T_LOG"
run "$MT" down
ok "server unreachable: clear error, exit 1, no forward" \
   '[[ $rc == 1 ]] && has "$out" "could not prepare the socket on down" && ! grep -q " -R " "$T_LOG"'

echo "the watchdog that mic-tunnel runs on the server"
WATCH=$(sed -n "s/^WATCH='\(.*\)'\$/\1/p" "$MT")
ok "the watchdog script is found in mic-tunnel" '[[ -n $WATCH ]]'
W=$T/wd; mkdir -p "$W"; mkfifo "$W/fifo"
start_watchdog() {   # start_watchdog <script> <socket>: reads lines from the fifo, which fd 9 holds open
    sh -c "$1" mic-tunnel "$2" <"$W/fifo" & wpid=$!
    exec 9>"$W/fifo"
    until pgrep -P "$wpid" timeout >/dev/null; do sleep 0.01; done   # it has read the socket's inode
}
mksock "$W/a.sock"
sh -c "$WATCH" mic-tunnel "$W/a.sock" </dev/null
ok "the connection ends: it deletes its socket" '[[ ! -e $W/a.sock ]]'
mksock "$W/b.sock"; start_watchdog "$WATCH" "$W/b.sock"
rm "$W/b.sock"; mksock "$W/b.sock"   # another tunnel's socket takes its place
exec 9>&-; wait "$wpid"
ok "it does not delete a socket that replaced its own" '[[ -S $W/b.sock ]]'
W1=${WATCH//timeout 15/timeout 1}
mksock "$W/c.sock"; start_watchdog "$W1" "$W/c.sock"
wait "$wpid"; exec 9>&-
ok "no line within the timeout (15 s; 1 s here): it deletes its socket" '[[ ! -e $W/c.sock ]]'
mksock "$W/d.sock"; start_watchdog "$W1" "$W/d.sock"
for _ in 1 2 3 4; do echo . >&9; sleep 0.5; done   # 2 s of lines, against a 1 s timeout
alive=no; if [[ -S $W/d.sock ]] && kill -0 "$wpid" 2>/dev/null; then alive=yes; fi
exec 9>&-; wait "$wpid"
ok "lines keep the tunnel open; when they end, it deletes its socket" '[[ $alive == yes && ! -e $W/d.sock ]]'
mksock "$W/e.sock"; start_watchdog "$WATCH" "$W/e.sock"
begin=$SECONDS; rm "$W/e.sock"; echo . >&9
wait "$wpid"; exec 9>&-
ok "its socket was deleted: it ends at the next line instead of waiting" '(( SECONDS - begin < 5 ))'

echo "mic-tunnel --install / --uninstall"
rm -f "$T_LOG"
run env FAKE_SYSTEMD_RC=1 "$MT" --install myserver
ok "install without a systemd user session: clear error, no unit" '[[ $rc == 1 && ! -e $U ]] && has "$out" "needs a running systemd user session"'
run env FAKE_SYSTEMD_RUN_RC=255 "$MT" --install myserver
ok "install when the background login fails: clear error, no unit, nothing enabled" \
   '[[ $rc == 1 && ! -e $U ]] && has "$out" "could not log in to myserver without a password" && ! grep -q "^systemctl" "$T_LOG"'
ok "install checks the login the way the service runs (systemd-run, BatchMode)" \
   'grep -qE "^systemd-run --user --wait --pipe --quiet ssh .* -o BatchMode=yes myserver true$" "$T_LOG"'
rm -f "$T_LOG"
run "$MT" --install myserver
ok "install: the service runs this script, by full path, for the host" 'grep -qxF "ExecStart=\"$(readlink -f "$MT")\" myserver" "$U"'
ok "install: the service restarts 5 s after it ends" 'grep -qx "Restart=always" "$U" && grep -qx "RestartSec=5" "$U"'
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
srv --setup
ok "setup twice: no backup of its own file" '[[ $rc == 0 && ! -e $C.before-mic-tunnel ]]'
echo "cookie-file = /home/me/laptop-cookie" >> "$C"
srv --setup
ok "setup again keeps a setting added to its file (cookie-file), once" \
   '[[ $rc == 0 && $(grep -c "^default-server" "$C") == 1 ]] && grep -qxF "cookie-file = /home/me/laptop-cookie" "$C"'
C2=$T/shome2/.config/pulse/client.conf
mkdir -p "${C2%/*}"; printf 'autospawn = no\ndefault-server = tcp:somewhere\n' > "$T/orig2"; cp "$T/orig2" "$C2"
SH=shome2 srv --setup
ok "setup with an existing client.conf: keeps it as a backup" 'cmp -s "$T/orig2" "$C2.before-mic-tunnel"'
ok "setup carries its other settings over, but not its default-server" \
   'grep -qx "autospawn = no" "$C2" && ! grep -q "tcp:somewhere" "$C2" && grep -q "Written by mic-tunnel-server" "$C2"'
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
: > "$FAKE_PACTL_OUT"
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
