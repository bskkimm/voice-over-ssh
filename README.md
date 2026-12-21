# voice-over-ssh

Talk to coding agents that run on a server you reach over SSH. voice-over-ssh lends the server the microphone of
the laptop you are sitting at, so voice input works there: Claude Code's `/voice` (tested), and other programs that
record through ALSA's default device or PulseAudio, such as Codex CLI's `/voice` (untested).

Voice input records on the computer where the agent runs. Over SSH that is the server, which has no microphone, so
for example [Claude Code's `/voice` does not work in SSH sessions](https://code.claude.com/docs/en/voice-dictation).
voice-over-ssh carries the laptop's sound server through an SSH tunnel:

```
 laptop (you are here)                         server (the agents run here)
 ─────────────────────                         ────────────────────────────
 microphone                                    agent /voice   (any pane, any session)
     │                                             │  records through ALSA → PulseAudio's client library
 PulseAudio / PipeWire  ◄═════ SSH tunnel ═════  $XDG_RUNTIME_DIR/mic.sock
                               (mic-tunnel)        ▲
                                                   └─ ~/.config/pulse/client.conf: "try mic.sock first"
                                                      (written by mic-tunnel-server --setup)
```

- Works in every session on the server, including sessions that were already running: no restart.
- Not tied to one agent: anything on the server that records through ALSA's default device or PulseAudio uses the
  laptop's microphone.
- Made for many panes and agents (tmux, Zellij): talk in whichever pane you are in.
- Uses whatever input the laptop has selected: its built-in microphone or a headset.
- When the laptop goes away (sleep, a network change, Ctrl+C), the server stops using the tunnel within 15 s, and
  new recordings there fall back to the server's own sound server.
- Two bash scripts. No daemon on the server: only the tunnel's own SSH session and its small watchdog.

## Requirements

| Machine | Needs |
|---|---|
| Client (the laptop or desktop PC you sit at) | Linux with PulseAudio or PipeWire (the default on most desktop Linux installs) and OpenSSH 7.6 or newer (tested with 8.9). For the background service, an SSH login without a password prompt (a key, or an ssh-agent that systemd knows). |
| Server | Linux with an OpenSSH server that allows forwarding to a socket path (the default; not `DisableForwarding yes` or `AllowStreamLocalForwarding no`). PulseAudio's client tools and ALSA plugin; on Debian/Ubuntu: `sudo apt install pulseaudio pulseaudio-utils libasound2-plugins alsa-utils`. The `pulseaudio` package is what makes ALSA's default device use PulseAudio; on a PipeWire server, see [Limitations](#limitations) instead. |
| Agent | Records through ALSA's default device or PulseAudio. Claude Code's `/voice` also needs a claude.ai login. |

Tested with an Ubuntu 22.04 server (PulseAudio 15.99, OpenSSH 8.9, systemd 249, fish and bash login shells), a Linux
laptop (GNOME on Wayland, PulseAudio) and Claude Code 2.1. For a Windows laptop, see [Windows laptop](#windows-laptop).

## Setup

Below, replace `myserver` with the name you use in `ssh myserver`.

**1. On the server**, install `mic-tunnel-server` and set it up once:

```sh
mkdir -p ~/.local/bin
curl -fsSL https://raw.githubusercontent.com/bskkimm/voice-over-ssh/main/bin/mic-tunnel-server -o ~/.local/bin/mic-tunnel-server
chmod +x ~/.local/bin/mic-tunnel-server
~/.local/bin/mic-tunnel-server --setup
```

If it prints a "Warning:" line, it names the package or setting that is missing.

**2. On the laptop**, install `mic-tunnel` and start the tunnel:

```sh
mkdir -p ~/.local/bin
curl -fsSL https://raw.githubusercontent.com/bskkimm/voice-over-ssh/main/bin/mic-tunnel -o ~/.local/bin/mic-tunnel
chmod +x ~/.local/bin/mic-tunnel
~/.local/bin/mic-tunnel --install myserver   # keeps it running in the background from every login (systemd)
# or, only for now, in this terminal:  ~/.local/bin/mic-tunnel myserver
```

`--install` first checks that the background service can log in without a password and forward a socket, and says
what to do if not.

**3. On the server**, check that sound arrives:

```console
$ ~/.local/bin/mic-tunnel-server --check --level
Laptop connected: my-laptop · microphone: alsa_input.pci-0000_00_1f.3.analog-stereo
Recording 2 s through ALSA's "default" device, which most recording programs use (the audio is not saved)...
Got 2.0 s of audio: peak 2401 of 32768, rms 147.9
```

**4. Talk.** In Claude Code, turn voice on once with `/voice`, then hold Space, speak, and let go. If the recording
stops while you still hold Space (key repeats can arrive unevenly over SSH), switch to `/voice tap`: tap Space to
start, and tap again to stop and send. In other agents, use their own voice input (untested).

On many distributions `~/.local/bin` is on your PATH from your next login; until then, type the full paths as above.
To update later, run the same `curl` lines again, and on the laptop run `~/.local/bin/mic-tunnel --install myserver`
again: it rewrites the service and restarts it.

## Everyday use

| You want to | Run |
|---|---|
| See whether the tunnel runs (laptop) | `systemctl --user status mic-tunnel` |
| Pause it until the next login (laptop) | `systemctl --user stop mic-tunnel` |
| Start it again (laptop) | `systemctl --user start mic-tunnel` |
| Stop starting it at login (laptop) | `mic-tunnel --uninstall` |
| Check from the server | `mic-tunnel-server --check --level` |
| Undo the server setup | `mic-tunnel-server --uninstall` |

- **Sleep and network changes.** Within 15 s of the laptop sleeping or losing its network, the server stops using
  the tunnel, so new recordings there do not wait on a laptop that cannot answer. After the laptop is back, the
  background service reconnects within about 20 s.
- **One computer at a time.** A `mic-tunnel` started in a terminal takes the microphone over, and the tunnel it
  replaces ends. A background one never takes over: it waits until the microphone is free.
- **Failures.** When the background service cannot connect (laptop offline, server down), it tries again every few
  seconds, which costs the server nothing. When another tunnel holds the microphone, it checks again every 30 s;
  when the server refuses the login, every 5 minutes, so the server does not see endless failed logins. To try at
  once: `systemctl --user restart mic-tunnel`.

## Privacy and security

- While the tunnel runs, **programs running as your user on the server control your laptop's sound server**, AI
  agents and whatever they run included. That is more than the microphone: they can record, play sound, unmute the
  microphone, and load sound-server modules. A module can make the laptop serve its microphone to its local network,
  and stays loaded after the tunnel stops.
- So use the tunnel only toward a server you trust, and pause it (`systemctl --user stop mic-tunnel`) while agents
  there work unattended on untrusted input such as web pages, issues or other people's code.
- If in doubt, list the modules on the laptop with `pactl list modules short`, and restart its sound server
  (`systemctl --user restart pipewire-pulse`, or `pulseaudio -k`).
- Other users on the server cannot reach the socket: it is in your private runtime directory (`/run/user/<uid>`,
  mode 0700). The server's administrators (root) can.
- Audio travels inside your SSH connection. The agent's speech-to-text service then receives it, as it would on a
  local machine; Claude Code's `/voice` sends it to Anthropic.
- The tunnel's own SSH connection never forwards your ssh-agent or X11 and never runs a `LocalCommand`, whatever your
  `~/.ssh/config` says. It stays up all day: forwarding would expose your keys and screen to the server, and a
  `LocalCommand` would run at every reconnect.
- Nothing changes system-wide: one file in your home directory on the server (`~/.config/pulse/client.conf`) and,
  with `--install`, one systemd user unit on the laptop.

## Other agents

- **Claude Code**: tested, as above.
- **Codex CLI**: it has a `/voice` mode. If it records through ALSA, as it appears to on Linux, it uses the tunnel
  the same way. Untested.
- **Antigravity CLI (Gemini)**: it has [its own way](https://antigravity.google/docs/cli/commands/voice/) to use your
  local microphone over SSH, so you may not need this. Untested together.
- **Anything else** that records through ALSA's default device or PulseAudio on the server: `mic-tunnel-server --check --level` tells
  you whether sound arrives the way most of them record.

## Windows laptop

Untested: run `mic-tunnel` inside WSL2 with WSLg (Windows 11, or a recent Windows 10). WSLg's sound server hears the
Windows microphone.

- Let it in: Settings → Privacy & security → Microphone → "Let desktop apps access your microphone".
- `ssh myserver` must work inside WSL.
- `--install` needs systemd in WSL (`[boot]` `systemd=true` in `/etc/wsl.conf`), and WSL runs only after you open it.

Without WSL, skip the tunnel and dictate on Windows itself: Windows voice typing (Win+H) or a dictation app types
the text into your terminal, and it reaches the server like typing.

## Troubleshooting

| Symptom | Cause and fix |
|---|---|
| `--check`: "no laptop connected" | `mic-tunnel` is not running on the laptop, or it is waiting to try again. There, `systemctl --user status mic-tunnel` shows its last message. |
| `--check`: "the laptop does not answer" | The laptop is asleep or changing networks. Wait about 20 s. |
| The service log says "another mic-tunnel holds the microphone" | Another computer, or a terminal run, has it. The background tunnel takes over within about 35 s after that one stops. To take over now, run `mic-tunnel myserver` in a terminal. |
| The service log says "refused the login" | The server no longer accepts this laptop's key (or its host key changed). Fix that, then `systemctl --user restart mic-tunnel`. |
| `mic-tunnel --install`: "the background service could not use myserver" | Either it cannot log in without a password (use a key without a passphrase, or make your ssh-agent known to systemd: `systemctl --user import-environment SSH_AUTH_SOCK`), or the server does not allow forwarding a socket (next row). Run `--install` again afterwards; it repeats the check. Or keep `mic-tunnel myserver` running in a terminal. |
| "remote port forwarding failed for listen path …/mic.sock" | The server's sshd does not allow forwarding to a socket path (`DisableForwarding yes`, `AllowStreamLocalForwarding no`), or your runtime directory there is missing (`echo $XDG_RUNTIME_DIR` there). Ask the server's administrator. |
| `mic-tunnel`: "your ssh config sets port forwards" (the background service stops) | They would collide with your own ssh sessions. Add a Host alias without `LocalForward`, `RemoteForward` and `DynamicForward` (same HostName, User and key), and use that name. If they come from `Host *`, leave the alias out there (`Host * !myserver-mic`). |
| "Protocol error" | A program on the server reaches the tunnel without this client.conf (through sudo, from a container, or with a `PULSE_CLIENTCONFIG` pointing elsewhere), so it tries shared memory, which cannot cross SSH. Run it as yourself. If client.conf itself was edited, run `mic-tunnel-server --setup`. |
| "Access denied" | The laptop's sound server wants a cookie (rare). Copy the laptop's `~/.config/pulse/cookie` to the server and add `cookie-file = <its path>` to `~/.config/pulse/client.conf`; `--setup` keeps that line. |
| The level check reports silence | The laptop's microphone is muted, or another input is selected in the laptop's sound settings. |
| The level check says "No audio arrived" | ALSA's default device does not go to PulseAudio on the server. Run `mic-tunnel-server --setup` and follow its warnings. |
| The level check works, `/voice` does not | Turn voice on (`/voice` in Claude Code; it needs a claude.ai login). On a server without a sound card, see [Limitations](#limitations). |
| One program never hears the laptop | It started while no PulseAudio was reachable. Restart it. This happens only on servers without their own PulseAudio. |

## How it works

1. `mic-tunnel` (laptop) asks the server, with `ssh myserver sh -s`, for `$XDG_RUNTIME_DIR/mic.sock`. Run in the
   background, it also asks whether another tunnel is connected (its watchdog runs, or its socket answers) and, if
   so, waits. Run in a terminal, it takes over.
2. It runs `ssh -R <a new name next to mic.sock>:<the laptop's sound server socket> myserver <watchdog>`. The
   watchdog first renames the new socket onto mic.sock in one step, so a takeover never leaves mic.sock missing, and
   a socket an earlier tunnel left there is simply replaced (sshd itself would not replace it). The laptop then sends
   the watchdog a line every 5 s. If the lines stop for 15 s, or the connection ends, the watchdog deletes the
   socket, but only if it is still this tunnel's (same inode and change time). It also ends the session when the
   socket was replaced.
3. On the laptop, ssh is stopped when the session ends, and after a gap of 15 s in the lines (the laptop slept), so
   the background service starts a new tunnel instead of keeping a useless one. SSH keep-alives every 5 s end a dead
   connection within 15 s. In the background, systemd starts a new try 5 s later; a busy microphone waits 30 s
   first, and a refused login 5 minutes.
4. Every ssh call ignores connection sharing, agent and X11 forwarding, `LocalCommand`, `RemoteCommand` and
   `RequestTTY` from your `~/.ssh/config`, gives up on a dead network after 10 s and, without a terminal, never
   waits at a password prompt.
5. `mic-tunnel-server --setup` (server) writes `~/.config/pulse/client.conf`:
   ```
   default-server = unix:/run/user/1000/mic.sock unix:/run/user/1000/pulse/native
   enable-shm = no
   enable-memfd = no
   ```
   - `default-server` lists the tunnel first and the server's own sound server second. Connecting to a missing or
     dead socket fails at once, so programs fall through to the second entry.
   - Shared memory is off because both ends see a local unix socket and would agree to pass audio through shared
     memory, which cannot cross SSH: the connection fails with "Protocol error". Without it, the audio goes through
     the socket itself.
6. Programs record through ALSA. Its `default` device goes to PulseAudio's client library, which reads client.conf
   for every new connection. That is why sessions that were already running work without a restart.

## Limitations

- Tested only as listed under [Requirements](#requirements).
- On servers where ALSA's `default` device goes to PipeWire directly (for example Ubuntu 24.04 desktop installs),
  client.conf is not read; `--setup` warns about it. Untested: putting the lines `pcm.!default pulse` and
  `ctl.!default pulse` in `~/.asoundrc` there should send it through PulseAudio's client library. Do not install the
  `pulseaudio` package on a PipeWire server.
- On a server without a sound card (`cat /proc/asound/cards` says "no soundcards", as on many cloud machines),
  Claude Code may refuse `/voice` before it records anything. Untested.
- The tunnel exposes the whole sound server, not only the microphone (see
  [Privacy and security](#privacy-and-security)). A microphone-only endpoint is future work.
- macOS laptops are not supported yet: macOS has no PulseAudio unless you install one.

## For AI agents setting this up

Any coding agent can follow these steps. Do them in order; each ends with a check.

1. Work out the two machines. The **laptop** is where the user sits and has the microphone. The **server** is where
   the user's coding agents run, reached from the laptop with `ssh <host>`. Ask the user for `<host>` if you are not
   sure. If you can run commands on only one of the machines, do its steps, and give the user the other machine's
   commands to run.
2. On the server:
   ```sh
   mkdir -p ~/.local/bin
   curl -fsSL https://raw.githubusercontent.com/bskkimm/voice-over-ssh/main/bin/mic-tunnel-server -o ~/.local/bin/mic-tunnel-server
   chmod +x ~/.local/bin/mic-tunnel-server
   ~/.local/bin/mic-tunnel-server --setup
   ```
   Check: it prints "Wrote …/pulse/client.conf". Show the user every "Warning:" line; installing packages needs
   their approval.
3. On the laptop:
   ```sh
   mkdir -p ~/.local/bin
   curl -fsSL https://raw.githubusercontent.com/bskkimm/voice-over-ssh/main/bin/mic-tunnel -o ~/.local/bin/mic-tunnel
   chmod +x ~/.local/bin/mic-tunnel
   ~/.local/bin/mic-tunnel --dry-run <host>
   ```
   Check: it prints `sound server: …`. Then, on Linux with systemd, run `~/.local/bin/mic-tunnel --install <host>`.
   Check: it prints "now runs in the background"; if it says the service could not use the host, show the user its
   advice. Without systemd, ask the user to keep `~/.local/bin/mic-tunnel <host>` running in a terminal.
   On a Windows laptop, run these inside WSL2 with WSLg (see [Windows laptop](#windows-laptop)). macOS laptops are
   not supported.
4. On the server, run `~/.local/bin/mic-tunnel-server --check --level` (from the laptop:
   `ssh <host> '~/.local/bin/mic-tunnel-server --check --level'`). Check: "Laptop connected" and a peak above 0. If
   the peak is 0, ask the user to speak and run it again.
5. Tell the user how to talk to their agent; in Claude Code: turn voice on with `/voice`, then hold Space.

Never run `mic-tunnel` on the server, never print PulseAudio cookie files, and never load modules or change settings
on the laptop's sound server.

## License

MIT. Not affiliated with Anthropic, OpenAI or Google.
