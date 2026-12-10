# aerotransition

Crossfade transitions between [AeroSpace](https://github.com/nikitabobko/AeroSpace) workspaces on macOS.

AeroSpace switches workspaces instantly. aerotransition captures the focused monitor, covers it with that frozen frame, runs the switch underneath, then fades the frame out, so the old workspace dissolves into the new one.

## Install

```sh
make cert      # once: self-signed signing cert, keeps permission across rebuilds (optional)
make install   # ~/.local/bin/aerotransition + launch agent
```

Grant **Screen & System Audio Recording** to aerotransition in System Settings → Privacy & Security, then `make restart`. Without it, commands still run, just without the fade.

## Usage

Wrap any workspace command:

```sh
aerotransition 'aerospace workspace 3'
```

The command is sent to the daemon; if the daemon isn't running, it runs directly.

In `aerospace.toml`:

```toml
alt-1 = "exec-and-forget ~/.local/bin/aerotransition 'aerospace workspace 1'"
alt-tab = "exec-and-forget ~/.local/bin/aerotransition 'aerospace workspace-back-and-forth'"
```

With [aeroswipe](https://github.com/je-boska/aeroswipe):

```
swipe_left = $HOME/.local/bin/aerotransition 'aerospace list-workspaces --monitor focused | aerospace workspace --wrap-around --stdin next'
```

## Options

Daemon arguments, set in `~/Library/LaunchAgents/local.aerotransition.plist`:

| option      | default | meaning                                   |
|-------------|---------|-------------------------------------------|
| `--fade`    | `0.15`  | fade duration, seconds                    |
| `--settle`  | `0.04`  | wait after the switch before fading       |
| `--verbose` | off     | log capture and command timings           |

`make logs` tails `~/Library/Logs/aerotransition.log`. `make uninstall` removes it.

## License

MIT
