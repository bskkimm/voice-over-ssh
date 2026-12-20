#!/usr/bin/env bash
# Tests for bin/mic-tunnel and bin/mic-tunnel-server. Stand-ins replace ssh, systemctl, pactl and arecord, so the
# tests need no network, server, laptop or sound hardware. They need bash, python3 (to make socket files) and
# script(1) from util-linux (to run a command in a terminal).    Run: tests/run.sh
set -u
ROOT=$(cd "$(dirname "$0")/.." && pwd)
MT=$ROOT/bin/mic-tunnel
MTS=$ROOT/bin/mic-tunnel-server
T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT
export T_LOG=$T/log FAKE_SERVER_RT=$T/server-rt FAKE_PACTL_OUT=$T/pactl.out FAKE_AUDIO=$T/audio.raw
pass=0 fail=0 out= rc=0

ok() {   # ok <name> <condition>: the condition is evaluated here, after the command under test ran
    if eval "$2"; then
        pass=$((pass + 1)); echo "ok   $1"
    else
        fail=$((fail + 1)); echo "FAIL $1"; sed 's/^/     | /' <<<"$out"
    fi
}
has() { grep -qF -- "$2" <<<"$1"; }
mksock() {   # make a unix socket file; it is bound by its short name, so long temporary paths are fine
    mkdir -p "${1%/*}" && python3 -c 'import os, socket, sys
os.chdir(sys.argv[1]); socket.socket(socket.AF_UNIX).bind(sys.argv[2])' "${1%/*}" "${1##*/}"
}
run() {   # run <command...>: with the stand-ins and a scratch environment; stdin is not a terminal
    out=$(env -u SSH_CONNECTION -u PULSE_SERVER -u MIC_TUNNEL_HOST PATH="$T/bin:$PATH" HOME="$T/home" \
              XDG_RUNTIME_DIR="$T/laptop-rt" XDG_CONFIG_HOME="$T/cfg" "$@" </dev/null 2>&1)
    rc=$?
}

mkdir -p "$T/bin" "$T/home" "$T/server-rt"
cat > "$T/bin/ssh" <<'EOF'
#!/usr/bin/env bash
echo "ssh $*" >> "$T_LOG"
if [[ " $* " == *" down "* ]]; then echo "ssh: connect to host down: Connection refused" >&2; exit 255; fi
# mic-tunnel's first call runs a script with `sh -s` on the server: run it here, in the "server's" runtime dir.
if [[ " $* " == *" sh -s "* ]]; then XDG_RUNTIME_DIR=$FAKE_SERVER_RT sh -s; fi
EOF
cat > "$T/bin/systemctl" <<'EOF'
#!/usr/bin/env bash
echo "systemctl $*" >> "$T_LOG"
EOF
cat > "$T/bin/pactl" <<'EOF'
#!/usr/bin/env bash
cat "$FAKE_PACTL_OUT"
EOF
cat > "$T/bin/arecord" <<'EOF'
#!/usr/bin/env bash
cat "$FAKE_AUDIO"
EOF
chmod +x "$T/bin/"*

echo "mic-tunnel (laptop side)"
mksock "$T/laptop-rt/pulse/native"

run "$MT"
ok "no host: prints usage, exit 2" '[[ $rc == 2 ]] && has "$out" "usage:"'
run "$MT" --help
ok "--help shows the commands" '[[ $rc == 0 ]] && has "$out" "mic-tunnel --install <ssh-host>"'
run env SSH_CONNECTION="10.0.0.1 50000 10.0.0.2 22" "$MT" myserver
ok "refuses to run inside an SSH session" '[[ $rc == 1 ]] && has "$out" "not inside an SSH session"'
run "$MT" "bad host"
ok "rejects a host name with a space" '[[ $rc == 2 ]]'
run "$MT" -oProxyCommand=x
ok "rejects a host that would be read as an ssh option" '[[ $rc == 2 ]]'

run "$MT" --dry-run myserver
ok "dry run: finds the per-user sound server" 'has "$out" "sound server: $T/laptop-rt/pulse/native"'
ok "dry run without a terminal: ssh never prompts (BatchMode)" 'has "$out" "BatchMode=yes"'
ok "dry run contacts nothing" '[[ ! -e $T_LOG ]]'
mksock "$T/other/pulse.sock"
run env PULSE_SERVER="unix:$T/other/pulse.sock" "$MT" --dry-run myserver
ok "an explicit unix: PULSE_SERVER wins" 'has "$out" "sound server: $T/other/pulse.sock"'
if [[ ! -e /mnt/wslg/PulseServer ]]; then
    run env XDG_RUNTIME_DIR="$T/empty" "$MT" --dry-run myserver
    ok "no sound server: clear error, exit 1" '[[ $rc == 1 ]] && has "$out" "no sound server found"'
fi
out=$(env -u SSH_CONNECTION -u PULSE_SERVER XDG_RUNTIME_DIR="$T/laptop-rt" \
          script -qec "$(printf '%q ' "$MT" --dry-run myserver)" /dev/null 2>&1 | tr -d '\r')
ok "dry run in a terminal: ssh may ask for a password (no BatchMode)" \
   '! has "$out" "BatchMode" && has "$out" "would run: ssh -N"'

: > "$T/server-rt/mic.sock"   # a file left by an earlier tunnel
run "$MT" myserver
ok "run: asks the server for the socket path with sh -s" 'grep -q " myserver sh -s$" "$T_LOG"'
ok "run: removes the socket file left by an earlier tunnel" '[[ ! -e $T/server-rt/mic.sock ]]'
ok "run: forwards the server socket to the laptop sound server" \
   'grep -qF -- "-R $T/server-rt/mic.sock:$T/laptop-rt/pulse/native myserver" "$T_LOG"'
ok "run: exit 0 when ssh ends normally" '[[ $rc == 0 ]]'
rm -f "$T_LOG"
run env MIC_TUNNEL_HOST=otherhost "$MT"
ok "the host defaults to \$MIC_TUNNEL_HOST" 'grep -q " otherhost$" "$T_LOG"'
run "$MT" down
ok "server unreachable: clear error, exit 1, no forward" \
   '[[ $rc == 1 ]] && has "$out" "could not prepare the socket on down" && ! grep -q " -R .* down$" "$T_LOG"'

rm -f "$T_LOG"
U=$T/cfg/systemd/user/mic-tunnel.service
run "$MT" --install myserver
ok "install: the service runs this script, by full path, for the host" \
   'grep -qxF "ExecStart=\"$(readlink -f "$MT")\" myserver" "$U"'
ok "install: the service restarts itself" 'grep -qx "Restart=always" "$U"'
ok "install: enables and (re)starts the service" \
   'grep -qx "systemctl --user enable mic-tunnel.service" "$T_LOG" && grep -qx "systemctl --user restart mic-tunnel.service" "$T_LOG"'
if command -v systemd-analyze >/dev/null; then
    out=$(systemd-analyze verify --user "$U" 2>&1)
    ok "install: systemd accepts the unit file" '! has "$out" "mic-tunnel.service"'
fi
run "$MT" --uninstall
ok "uninstall: disables the service and removes its file" \
   '[[ ! -e $U ]] && grep -qx "systemctl --user disable --now mic-tunnel.service" "$T_LOG"'

echo "mic-tunnel-server (server side)"
srv() { run env XDG_RUNTIME_DIR="$T/server-rt" XDG_CONFIG_HOME="$T/${CFG:-scfg}" "$MTS" "$@"; }
C=$T/scfg/pulse/client.conf

srv --check
ok "check before setup: says to run --setup" '[[ $rc == 1 ]] && has "$out" "--setup"'
srv --setup
ok "setup: the tunnel socket first, this machine's sound server second" \
   'grep -qxF "default-server = unix:$T/server-rt/mic.sock unix:$T/server-rt/pulse/native" "$C"'
ok "setup: shared memory off" 'grep -qx "enable-shm = no" "$C" && grep -qx "enable-memfd = no" "$C"'
srv --setup
ok "setup twice: no backup of its own file" '[[ $rc == 0 && ! -e $C.before-mic-tunnel ]]'

C2=$T/scfg2/pulse/client.conf
mkdir -p "${C2%/*}"; echo "autospawn = no" > "$C2"
CFG=scfg2 srv --setup
ok "setup with an existing client.conf: keeps it as a backup" \
   '[[ $(cat "$C2.before-mic-tunnel") == "autospawn = no" ]] && grep -q "Written by mic-tunnel-server" "$C2"'
CFG=scfg2 srv --uninstall
ok "uninstall: puts the earlier client.conf back" '[[ $(cat "$C2") == "autospawn = no" && ! -e $C2.before-mic-tunnel ]]'
CFG=scfg2 srv --uninstall
ok "uninstall: leaves a client.conf it did not write alone" '[[ $(cat "$C2") == "autospawn = no" ]] && has "$out" "left as it is"'

printf 'Server String: unix:%s\nHost Name: laptop1\nDefault Source: mic1\n' "$T/server-rt/mic.sock" > "$FAKE_PACTL_OUT"
srv --check
ok "check: names the connected laptop and its microphone" '[[ $rc == 0 ]] && has "$out" "Laptop connected: laptop1 · microphone: mic1"'
printf '\x64\x00\x9c\xff' > "$FAKE_AUDIO"   # two samples: 100 and -100
srv --check --level
ok "level: reports the peak and rms of what arrived" '[[ $rc == 0 ]] && has "$out" "peak 100 of 32768, rms 100.0"'
printf '\x00\x00\x00\x00' > "$FAKE_AUDIO"
srv --check --level
ok "level: all zeros is reported as silence" 'has "$out" "all silence"'
: > "$FAKE_AUDIO"
srv --check --level
ok "level: nothing recorded is an error" '[[ $rc == 1 ]] && has "$out" "No audio arrived"'
printf 'Server String: /run/user/1/pulse/native\nHost Name: server1\n' > "$FAKE_PACTL_OUT"
srv --check
ok "check: only this machine's own sound server means no laptop" '[[ $rc == 1 ]] && has "$out" "no laptop connected"'
srv
ok "no option means --check" '[[ $rc == 1 ]] && has "$out" "no laptop connected"'
srv --bogus
ok "unknown option: exit 1" '[[ $rc == 1 ]] && has "$out" "unknown option"'

echo "$pass passed, $fail failed"
[[ $fail == 0 ]]
