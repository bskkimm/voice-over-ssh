# voice-over-ssh

Use **Claude Code's `/voice`** on a server you reach over SSH, with the microphone of the laptop you are sitting at.

Claude Code records your voice on the computer where `claude` runs. Over SSH that is the server, which has no
microphone, so [`/voice` does not work in SSH sessions](https://code.claude.com/docs/en/voice-dictation).
voice-over-ssh lends the server your laptop's microphone through an SSH tunnel:

```
 laptop (you are here)                         server (Claude Code runs here)
 ─────────────────────                         ──────────────────────────────
 microphone                                    claude /voice   (any pane, any session)
     │                                             │  records through ALSA → PulseAudio's client library
 PulseAudio / PipeWire  ◄═════ SSH tunnel ═════  $XDG_RUNTIME_DIR/mic.sock
                               (mic-tunnel)        ▲
                                                   └─ ~/.config/pulse/client.conf: "try mic.sock first"
                                                      (written by mic-tunnel-server --setup)
```

- Works in every Claude Code session on the server, including sessions that were already running: no restart.
- Uses whatever input the laptop has selected: its built-in microphone or a headset.
- Made for many panes and agents (tmux, Zellij): hold Space in whichever pane you are in.
- When the tunnel is down, programs on the server fall back to the server's own sound server; nothing breaks.
- Two small bash scripts. Nothing is installed system-wide, and nothing runs on the server.

## Setup

You need a Linux laptop with PulseAudio or PipeWire (most desktops) and a Linux server you reach with `ssh`.
For a Windows laptop, see [Windows laptop](#windows-laptop). Below, replace `myserver` with the name you use in
`ssh myserver`.

**1. On the server**, install `mic-tunnel-server` and set it up once:

```sh
mkdir -p ~/.local/bin
curl -fsSL https://raw.githubusercontent.com/bskkimm/voice-over-ssh/main/bin/mic-tunnel-server -o ~/.local/bin/mic-tunnel-server
chmod +x ~/.local/bin/mic-tunnel-server
~/.local/bin/mic-tunnel-server --setup
```

**2. On the laptop**, install `mic-tunnel` and start the tunnel:

```sh
mkdir -p ~/.local/bin
curl -fsSL https://raw.githubusercontent.com/bskkimm/voice-over-ssh/main/bin/mic-tunnel -o ~/.local/bin/mic-tunnel
chmod +x ~/.local/bin/mic-tunnel
~/.local/bin/mic-tunnel --install myserver   # keeps it running in the background from every login (systemd)
# or, only for now, in this terminal:  ~/.local/bin/mic-tunnel myserver
```

**3. On the server**, check that sound arrives:

```console
$ mic-tunnel-server --check --level
Laptop connected: my-laptop · microphone: alsa_input.pci-0000_00_1f.3.analog-stereo
Recording 2 s through ALSA "default", the path Claude Code records from (the audio is not saved)...
Got 2.0 s of audio: peak 2401 of 32768, rms 147.9
```

**4. In Claude Code**, turn voice on once with `/voice`, then hold Space, speak, and let go.
If the recording stops while you still hold Space (key repeats can arrive unevenly over SSH), switch to
`/voice tap`: tap Space to start and tap it again to stop.

If a command is "not found", open a new terminal (on many distributions `~/.local/bin` joins your PATH at login),
or type the full path as above. To update later, run the same `curl` lines again, then
`systemctl --user restart mic-tunnel` on the laptop.

## Everyday use

| You want to | Run |
|---|---|
| See whether the tunnel runs (laptop) | `systemctl --user status mic-tunnel` |
| Pause it until the next login (laptop) | `systemctl --user stop mic-tunnel` |
| Start it again (laptop) | `systemctl --user start mic-tunnel` |
| Stop starting it at login (laptop) | `mic-tunnel --uninstall` |
| Check from the server | `mic-tunnel-server --check --level` |
| Undo the server setup | `mic-tunnel-server --uninstall` |

The background service brings the tunnel back by itself after sleep, a network change or a server reboot, within
about a minute. One laptop at a time: the laptop whose tunnel started last is the one the server hears.

## Privacy and security

- While the tunnel runs, **any program running as your user on the server can record from your laptop's microphone
  and play sound on it**, AI agents included. Pause the tunnel when you do not want that.
- Other users on the server cannot reach it: the socket is in your private runtime directory (`/run/user/<uid>`,
  mode 0700). The server's administrators (root) can.
- Audio travels inside your SSH connection. Claude Code's `/voice` then sends it to Anthropic for transcription, as
  it does on a local machine.
- Nothing changes system-wide: one file in your home directory on the server (`~/.config/pulse/client.conf`) and,
  with `--install`, one systemd user unit on the laptop.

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
| `--check` says "no laptop connected" | `mic-tunnel` is not running on the laptop. There: `systemctl --user status mic-tunnel`. |
| "Protocol error" | Shared memory is on, because client.conf is missing or was edited. Run `mic-tunnel-server --setup`. |
| "Access denied" | The laptop's sound server wants a cookie (rare). Copy the laptop's `~/.config/pulse/cookie` to the server and add `cookie-file = <its path>` to client.conf. |
| The level check reports silence | The laptop's microphone is muted, or another input is selected in the laptop's sound settings. |
| The level check works, `/voice` does not | Turn voice on with `/voice`; it needs Claude Code to be logged in with a claude.ai account. |
| It stops after sleep | With `--install`, wait up to a minute. Without it, start `mic-tunnel` again. |

## How it works

1. `mic-tunnel` (laptop) asks the server for `$XDG_RUNTIME_DIR/mic.sock`, removes a socket file left there by an
   earlier tunnel (sshd does not replace one), and runs `ssh -N -R <that path>:<the laptop's sound server socket>`.
   It sends a keep-alive every 15 s, so a dead connection ends within 45 s and the service starts a new one.
2. `mic-tunnel-server --setup` (server) writes `~/.config/pulse/client.conf`:
   ```
   default-server = unix:/run/user/1000/mic.sock unix:/run/user/1000/pulse/native
   enable-shm = no
   enable-memfd = no
   ```
   - `default-server` lists the tunnel first and the server's own sound server second. Connecting to a missing or
     stale socket fails at once, so programs fall through to the second entry.
   - Shared memory is off because both ends see a local unix socket and would agree to pass audio through shared
     memory, which cannot cross SSH: the connection fails with "Protocol error". Without it, the audio goes through
     the socket itself.
3. Claude Code records through ALSA. Its `default` device goes to PulseAudio's client library, which reads
   client.conf for every new connection. That is why sessions that were already running work without a restart.

## Limitations

- Tested with an Ubuntu 22.04 server running PulseAudio, a Linux laptop (GNOME on Wayland, PulseAudio) and Claude
  Code 2.1.
- On servers where ALSA's `default` device goes to PipeWire directly (for example Ubuntu 24.04 desktop installs),
  client.conf is not read; `--setup` warns about it. Untested; pointing ALSA's `default` at the `pulse` plugin
  should work.
- macOS laptops are not supported yet: macOS has no PulseAudio unless you install one.
- One laptop at a time.

## For AI agents setting this up

Do these steps in order; each one ends with a check.

1. Work out the two machines. The **laptop** is where the user sits and has the microphone. The **server** is where
   Claude Code runs, reached with `ssh <host>`. Ask the user for `<host>` if you are not sure.
2. On the server: install `mic-tunnel-server` (Setup, step 1) and run `mic-tunnel-server --setup`.
   Check: it prints "Wrote …/pulse/client.conf". Tell the user about any "Warning:" line.
3. On the laptop: install `mic-tunnel` (Setup, step 2) and run `mic-tunnel --dry-run <host>`.
   Check: it prints `sound server: …`. Then run `mic-tunnel --install <host>` (Linux with systemd), or ask the user
   to keep `mic-tunnel <host>` running in a terminal.
4. On the server: run `mic-tunnel-server --check --level`.
   Check: "Laptop connected" and a peak above 0. If the peak is 0, ask the user to speak and run it again.
5. Tell the user to turn voice on in Claude Code with `/voice` and to hold Space to talk.

Never run `mic-tunnel` on the server, and never print the contents of PulseAudio cookie files.

## License

MIT. Not affiliated with Anthropic.
