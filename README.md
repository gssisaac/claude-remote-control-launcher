# Claude Remote Control Launcher

**Keep `claude remote-control` running in all your projects, with no terminal tab per project.**

**[⬇ Download the latest release](https://github.com/gssisaac/claude-remote-control-launcher/releases/latest)** · macOS 14+ · Apple silicon & Intel · free, MIT

## The goal: every project folder ready on claude.ai

This is what you get. Every project on your Mac shows up in the claude.ai/code (or Claude app) folder picker as **running**, ready to take a task from your phone or browser:

![All project folders running on claude.ai](docs/claude-folders.png)

[Claude Code Remote Control](https://code.claude.com/docs/en/remote-control) makes that possible, but a folder appears only while a `claude rc` process is running in it. With 8 projects that's 8 terminal tabs, and you have to restart them after every reboot.

This small native macOS app does it for you. Check the folders you want and it keeps a `claude rc` running in each one, in the background. It starts them again when you log in.

![Demo](docs/demo.gif)

## Features

- **Folder tree with checkboxes.** Pick a root (default `~/Projects`), expand it, and check any project folders. Git repos and packages count as projects, so the tree stops there.
- **Always on.** Your selection is saved. On launch every checked folder gets its own `claude rc`. If a process exits, it restarts with backoff.
- **No duplicates.** If a `claude rc` is already running in a folder (for example in an old terminal tab), it is killed and replaced, so each folder has exactly one.
- **Status at a glance.** Each folder shows a dot:
  - 🟢 connected (with the claude.ai link)
  - 🟡 starting
  - 🔴 needs you
  - ⚪ off
- **Safe first run.** For a folder you haven't trusted yet, Claude Code asks *"Trust this folder?"*. The app never answers that for you. It shows a **Trust & Start** button, and the folder starts only when you click it.
- **Per-folder buttons.** **Open** the session in claude.ai, **restart** it, or view its **log** (`~/Library/Logs/RCLauncher/<folder>.log`).
- **Permission mode per folder.** The default is **Allow all** (`bypassPermissions`): Claude runs commands and edits files without asking, and without a safety check. Pick Auto, Accept edits, Plan or Manual for one folder in its row, or change **Default permissions** at the bottom for all of them. A folder picks up the change when it restarts. See [permission modes](https://code.claude.com/docs/en/permission-modes).
- **Launch at login** (on by default) and a menu-bar icon (📡): closing the window keeps everything running; quit from the menu-bar icon.
- **Clean quit.** Quitting the app stops every `claude rc` it started.
- **Tiny.** One Swift file, no dependencies, universal binary (Apple silicon + Intel).

![Screenshot](docs/screenshot.png)

## Requirements

- macOS 14 Sonoma or later
- [Claude Code](https://code.claude.com) installed and logged in with a subscription that includes Remote Control. `claude` must be on your login-shell `PATH`, so check that `zsh -lc 'which claude'` prints a path.
- To build from source: Xcode Command Line Tools (`xcode-select --install`)

## Install

### Option A: download the app (quickest)

Download `ClaudeRemoteControlLauncher-*.zip` from the **[latest release](https://github.com/gssisaac/claude-remote-control-launcher/releases/latest)**, unzip it and move the app to `/Applications`. The app is ad-hoc signed, not notarized, so macOS will block the first launch. Clear the quarantine flag once:

```bash
xattr -dr com.apple.quarantine "/Applications/Claude Remote Control Launcher.app"
```

### Option B: build from source (takes 30 seconds)

```bash
git clone https://github.com/gssisaac/claude-remote-control-launcher.git
cd claude-remote-control-launcher
./build.sh
```

`build.sh` compiles the app, installs it to `/Applications/Claude Remote Control Launcher.app` and launches it. Run `./build.sh --no-install` to only build into `build/`.

## How to use

1. **Open the app.** It lists the folders inside `~/Projects`. Click **Change…** to use another root.
2. **Expand and check** the project folders you want reachable from your phone or browser.
3. **Watch the dots.** Green means it's live. A red dot with **Trust & Start** means Claude Code wants you to trust the folder the first time. Click it once and it's remembered.
4. **Open claude.ai/code or the Claude app.** Each checked folder now appears in the folder picker as running on your Mac (like the screenshot at the top), ready to take a task.
5. **Launch at login** is on by default, so just close the window and forget about it. The 📡 menu-bar icon brings it back.

Unchecking a folder stops its `claude rc`. Checking it again starts a fresh one.

## How it works

For each checked folder the app runs

```
/usr/bin/script -q /dev/null /bin/zsh -lc 'exec claude rc --spawn=same-dir --permission-mode bypassPermissions'
```

in that folder.

- `script` gives `claude` a real pseudo-terminal, so its interactive UI works exactly as it does in Terminal.
- The login shell provides your normal `PATH`.
- `--spawn=same-dir` (Claude Code's own default) skips the one-time spawn-mode question.
- `--permission-mode` is the folder's own mode, or **Default permissions** if it has none.

Output goes to the per-folder log. The app reads it to find the session link and to spot the trust prompt.

Before starting a folder, the app looks for existing `claude rc` / `claude remote-control` processes whose working directory is that folder, sends them SIGTERM, then SIGKILL if they are still alive after 1.5 s.

Settings live in the app's `UserDefaults` (`com.strum.rclauncher`). Delete them to reset:

```bash
defaults delete com.strum.rclauncher
```

## FAQ

**Does this give Claude more access than running `claude rc` myself?**
By default, yes. New sessions start in `bypassPermissions` mode, so Claude acts on your Mac without asking first. Anthropic recommends that mode only for isolated containers and VMs. To be asked, set **Default permissions** to **Auto** or **Manual**. Your deny and ask rules still apply in every mode. The only answer it ever types for you is the trust prompt, and only after you click **Trust & Start**.

**A folder stays yellow.**
Click the log icon to see what `claude rc` is printing. If it's stuck on "enter to confirm" in a new folder, update to 1.3.1 or later: older versions don't recognize Claude Code's newer trust menu. Otherwise it's usually waiting on a prompt this app doesn't know yet, or `claude` isn't on your login-shell `PATH`. Issues and PRs are welcome.

**Can I use worktree mode?**
Not yet. The app passes `--spawn=same-dir`. It's a one-line change in `Sources/main.swift` if you want worktrees.

## Development

Everything is in [`Sources/main.swift`](Sources/main.swift): about 500 lines of SwiftUI and AppKit, with no Xcode project.

- To regenerate the icon, run `swift scripts/make-icon.swift && iconutil -c icns AppIcon.iconset`.
- To run the app with fake folders and no real `claude` processes, which is how the demo above was recorded:

```bash
RCL_DEMO_ROOT=/path/to/fake/Projects "build/Claude Remote Control Launcher.app/Contents/MacOS/RCLauncher"
```

## License

[MIT](LICENSE)

*Not affiliated with or endorsed by Anthropic. "Claude" and "Claude Code" are trademarks of Anthropic.*
