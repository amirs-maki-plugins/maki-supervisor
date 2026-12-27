# maki-supervisor

Supervisor watch source and tools for [maki-monitor](https://github.com/amirfr3/maki-monitor).

Layers two monitor slots:

- `monitor.watch_sources`: records read from `~/.local/state/maki/supervisor/*.json`.
  A run with unfinished agents wakes its owning session on a new digest,
  stays quiet while a live `sup_watch.py` owns the wake (with a `pgrep`
  probe on load and focus), and wakes when `watch_until` lapses.
- `monitor.turn_end`: session renewal (autocompaction). A session over
  200k context tokens that owns a running registry is renewed from
  `skills/supervisor/RENEW.md` and retired from later wakes.

Provides `supervisor_session`, `supervisor_judge`, `/supervisor`,
`/supervisor-stop`, `/supervisor-status`, `/supervisor-ignore`.

The plugin stays unloaded, with one warning and no tools or commands, when
`maki-monitor` is not loaded. Its package name sorts before `maki-supervisor`,
so the monitor tools exist when this plugin loads.

Requires the `maki-monitor` package. Permissions: `fs_read`, `fs_write`,
`env`, `run`, `agent`, `session_write`. `MAKI_MONITOR_STATE_ROOT` and
`MAKI_MONITOR_CONFIG_ROOT` override the roots for tests.

## Tests

```sh
cargo nextest run
```

The tests load `maki-monitor` and this package into one real `maki-lua` host.
They look for the monitor package next to this repo; set
`MAKI_MONITOR_PACKAGE_DIR` to point elsewhere.
