# Curtain Lite

Only the **Keep Awake curtain** of ThreeFingerSwitcher, as a small menu-bar app with no trackpad
gestures and no multitouch framework. It builds with the Command Line Tools alone, on Intel and
Apple-silicon Macs. Made for the office Mac `zion` (Intel).

While the curtain is up:
- every display is dimmed to 0 (keyboard backlight too) and the Mac never sleeps or idle-locks;
- a person's keyboard, mouse and trackpad input is swallowed with no message;
- input from trusted apps passes, so agents keep working on the screen (default: Vex, Vex Dev,
  Screen Sharing; setting `keepAwakeTrustedApps`);
- the owner ends it with Touch ID where the Mac can read a finger, else with the login password in
  the app's own blind card (type it and press Return, even on a black screen);
- if the app dies with the curtain up, its watchdog locks the Mac.

Raise it with **Control-Option-Command-L**, the menu-bar item, or `open -g curtainlite://on`.
Nothing but the owner's finger or password lowers it.

## Password-only mode (new here)
On a Mac with no usable Touch ID (Intel with the lid closed, no enrolled finger, or a Magic Keyboard
with Touch ID, whose sensor Intel Macs cannot read) the owner check runs password-only: no Touch ID
evaluation, no focus grab while agents work, and a person's first input opens the blind password card.
The three changed files are marked `CURTAIN LITE`; the rest are copies of
`Sources/ThreeFingerSwitcher/App` and `Windows` at commit 1714192.

## Idle raise: the curtain is the screen saver
With the curtain down, Curtain Lite counts the time since the last input from a person. Input from
trusted apps (agents, Screen Sharing) does not count. After `idleRaiseSeconds` (default 300) it raises
the curtain by itself, so the curtain comes up before Apple's screen saver or display sleep. It does
nothing over the macOS lock screen. While the curtain is up it holds the no-display-sleep assertion and
pokes user activity on its heartbeat, so the display never sleeps and the Mac never idle-locks.
Change it with `defaults write ai.shift.curtain-lite idleRaiseSeconds -int <s>` (0 = off) and relaunch.
For this to win, keep the macOS screen saver off (`defaults -currentHost write com.apple.screensaver
idleTime -int 0`) and macOS display sleep longer than `idleRaiseSeconds`.

## Build and install
```bash
./scripts/make-dev-cert.sh          # once: a stable signing identity, so grants survive rebuilds
INSTALL=1 ./scripts/build-app.sh    # builds and installs ~/Applications/Curtain Lite.app
open -g "$HOME/Applications/Curtain Lite.app"
```
Then grant **Accessibility** and **Input Monitoring** to Curtain Lite in System Settings once.

## Evidence of state
Same files as ThreeFingerSwitcher: marker `~/Library/Application Support/ThreeFingerSwitcher/curtain.active`,
the `--curtain-watchdog` process, `Keep Awake automation` in `pmset -g assertions`, and the log
`~/Library/Logs/ThreeFingerSwitcher/keep-awake-guard.log`.
