# Auto Hide

Auto Hide is a small, native macOS menu-bar app that automatically hides apps whose windows are no longer visible. Its goal is to **lower CPU usage of the WindowServer process and make the system feel smoother**, especially when many applications are open.

It uses macOS's native **Hide** behaviour rather than minimising individual windows. When none of a background app's document or floating windows is visible, Auto Hide hides that app. Switch back with **Command-Tab** or click its Dock icon to reveal its non-minimised windows again.

The menu-bar menu offers **Unhide All** (reveal every hidden app and restore parked windows), **Pause Hiding** (stop hiding until resumed — useful while presenting), optional **Deep Tidy**, and three submenus: **Report** (WindowServer CPU and per-app dead area), **Compositor** (settings toggles), and **Displays** (refresh-rate switching), plus **Quit Auto Hide**.

## Why hide windows?

WindowServer manages and composites the macOS desktop. Auto Hide is intended to reduce unnecessary window-related work by explicitly hiding applications you cannot currently see, without closing them or interrupting your workflow with minimised windows in the Dock.

**Performance gains are a goal, not a guarantee.** macOS already detects covered windows, and applications differ in how they respond to being covered or hidden. Auto Hide also has a small scanning workload of its own. The effect on WindowServer CPU usage depends on your applications, displays, and workload; no measured CPU reduction is claimed here. [Apple's visibility guidance](https://developer.apple.com/library/archive/documentation/Performance/Conceptual/power_efficiency_guidelines_osx/WorkWhenVisible.html) explains how apps can stop unnecessary work when their windows are occluded.

To evaluate it on your Mac, compare sustained WindowServer CPU usage in Activity Monitor with Auto Hide running and stopped, using the same apps, window arrangement, and display settings. Let window animations settle before comparing.

## Behaviour

- Hides **whole background applications**, not individual windows. One visible document or floating window keeps its app open — and so does an overlay or HUD above the normal window level (a quick-action panel like BoltAI's shortcut research window), which draws over other apps' windows even where the rectangles overlap.
- Checks visibility across all connected displays. Even a partly visible window is left alone.
- Counts only the **frontmost app's** windows as covering a background window. The window manager's window list does not report a reliable front-to-back order (verified on macOS 27), so background windows are never assumed to sit in front of each other — hiding slightly less is the safe trade-off.
- Never hides the foreground application, or known meeting and presentation apps (Zoom, Microsoft Teams, Webex, FaceTime, Slack).
- Does not let an app's menu-bar icon prevent its covered document windows from being hidden.
- Leaves apps alone when one of their windows lives on another Mission Control Space; those windows are not composited anyway, and hiding the app would make the window vanish when you switch to that Space.
- Re-evaluates everything it hid whenever the window layout or the active Space changes, so a hidden window comes back as soon as whatever covered it goes away.
- Scans about once per second, slowing to every five seconds when the desktop is quiet and WindowServer is idle, and speeding back up when WindowServer CPU rises or something changes. Requires stable invisibility before hiding (faster when WindowServer is hot) and rechecks visibility immediately before acting.
- Optional **Deep Tidy** parks fully covered background windows by minimising them after about three minutes of invisibility: a minimised window keeps only a static Dock thumbnail, so the compositor stops working on it. Parked windows return when their app is activated, when you switch Spaces, or via **Unhide All**. Deep Tidy is the only feature that needs a permission (Accessibility, requested when you enable it).
- The **Report** submenu shows WindowServer's CPU usage, how many apps are hidden and windows parked, and which apps keep the most covered (dead) area on screen.
- The **Compositor** submenu toggles **Reduce Transparency**, **Reduce Motion**, **Dock Auto-Hide**, and **Disable Stage Manager** — settings that measurably cut compositor work — with a one-click **Quiet Mode**.
- The **Displays** submenu switches a display between its refresh rates (fewer frames per second, less compositing) without opening System Settings.
- Pauses hiding while a mouse button is held, the displays are asleep, or the user session is inactive.
- Leaves manually minimised windows minimised. Hiding and switching back do not undo manual minimisation.
- Has no preferences, accounts, telemetry, or third-party runtime dependencies.

### Limits to be aware of

- **Hiding is app-wide.** An app hidden on one Space is hidden everywhere. Auto Hide compensates: apps with windows on other Spaces are left alone, and everything it hid is revealed when you switch Spaces or when the window layout changes, but hiding is never a per-window or per-Space operation.
- **Do not hide an app whose window you are sharing in a meeting.** Hiding removes the window from the screen, which can disturb or freeze the shared view. Meeting apps themselves are never hidden; if you share a window of another background app, choose **Pause Hiding** first. The **Unhide All** menu item reveals everything at once if a window ever seems to be missing.
- Visibility is estimated from rectangular window bounds and window-level opacity, without capturing screen pixels. Unusually shaped windows or per-pixel transparency may be classified imperfectly. Windows above the normal level (overlays, HUDs, open menus) count as visible whenever they intersect a display; menu-bar strips and status items do not.
- Hiding does **not** quit or suspend an app. Background computation, downloads, and other work can continue.
- Windows already minimised by an older version of Auto Hide need to be reopened manually once.

## Download

[Download Auto Hide v1.0.1 for Apple Silicon](https://github.com/vitobotta/auto-hide/releases/download/v1.0.1/Auto-Hide-v1.0.1-macos-arm64.zip) (**macOS 13 or later**). Intel Macs can [build from source](#build-locally).

1. Extract the ZIP, then drag **Auto Hide.app** into **Applications**.
2. Open the app. Its icon appears in the menu bar, not the Dock.
3. To stop it, choose **Quit Auto Hide** from its menu-bar menu.

The download is ad-hoc signed, **not Developer ID-signed or notarised**. If macOS blocks it, try opening it once, then use **System Settings > Privacy & Security > Open Anyway** only if you trust this download. No Accessibility or Screen Recording permission is required.

The [release page](https://github.com/vitobotta/auto-hide/releases/tag/v1.0.1) includes the source code and a `SHA256SUMS` file for checking the ZIP's integrity.

## Requirements

- **macOS 13 Ventura or later** to run the app.
- A **Swift 6-capable Xcode or Xcode Command Line Tools installation** to build it, such as Xcode 16 or newer.
- `make`, `git`, and the standard Apple development tools. No package manager or third-party libraries are needed.

The Makefile builds a single-architecture app for the current build environment (`arm64` or `x86_64`), not a universal binary.

## Build locally

If you do not already have the Apple command-line tools, install them:

```sh
xcode-select --install
```

Check that your selected toolchain supports Swift 6:

```sh
xcrun swiftc --version
```

Clone and build:

```sh
git clone https://github.com/vitobotta/auto-hide.git
cd auto-hide
make
```

The build creates **`Auto Hide.app`** in the repository directory and ad-hoc signs it for local use. It is not Developer ID-signed or notarised.

To try it without installing, first quit any existing copy of Auto Hide, then run:

```sh
open "Auto Hide.app"
```

Alternatively, `make run` builds and opens the app in one step. Its icon appears in the menu bar, not the Dock.

## Install or update locally

First quit any running copy using **Quit Auto Hide** in its menu-bar menu. Then drag the built **`Auto Hide.app`** into **Applications**, replacing the previous copy if necessary.

Or, from the repository directory:

```sh
ditto "Auto Hide.app" "/Applications/Auto Hide.app"
open "/Applications/Auto Hide.app"
```

Keep only one copy running at a time. To uninstall, quit Auto Hide and remove it from Applications.

Out of the box the app needs **no permissions at all**. The optional **Deep Tidy** mode uses Accessibility to minimise and restore windows and asks for that permission the first time you enable it; nothing else needs one. The optional interactive development check below also uses Accessibility to control its temporary fixture windows.

## Development checks

Run the visibility and debounce regression checks (also run in GitHub Actions on every push):

```sh
make check
```

An optional live check exercises whole-app hiding, visible sibling windows, native restoration, menu-bar icons, and preservation of manual minimisation:

```sh
make check-hiding
```

The live check requires **macOS 14 or later**, a running copy of the current Auto Hide build, and **Accessibility permission for the terminal running the check** under **System Settings > Privacy & Security > Accessibility**. It creates temporary apps and windows and changes the foreground app. Let it run without moving windows, using the mouse, or switching apps.

Build output (`Auto Hide.app` and `.build/`) is excluded from version control.
