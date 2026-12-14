# RC Launcher

A tiny macOS menu-bar + window app that keeps `claude rc` (Claude Code Remote Control) running in every project folder you check — no more opening a terminal per project.

- Pick a root folder (default `~/Projects`), expand it and check the project folders you want.
- On launch it starts `claude rc` in each checked folder inside a background pty (`script`), remembers your selection, and restarts a session if it exits.
- If a `claude rc` is already running in that folder, it is killed and replaced.
- First run of an untrusted folder shows **Trust & Start** (answers Claude Code's folder-trust prompt only when you click it).
- Each row shows the claude.ai link (**Open**), restart and log buttons. Logs: `~/Library/Logs/RCLauncher/<project>.log`.
- Optional **Launch at login**. Quitting the app stops every rc it started.

## Build

```bash
./build.sh   # builds, installs to /Applications/RC Launcher.app, launches
```

Requires macOS 14+, Xcode command-line tools, and `claude` on your login-shell PATH.
