---
name: ios-simulator-verify
description: Use when checking that an iOS app builds, launches and renders on a simulator, taking simulator screenshots in light or dark mode, at a Dynamic Type size or of several screens, tapping, typing, switching tabs, rotating or reading the accessibility tree in a simulator app, running an Xcode scheme's tests on a simulator, or before you run xcrun simctl against a booted or shared simulator.
---

# iOS simulator verify

`ios-sim-verify` builds the app, runs it on a new simulator that only this run uses, saves screenshots and deletes the simulator when it exits. It deletes the simulator after a failure or an interrupt too. It is in this skill's `bin/`, on PATH where skillsync installed the skill. Codex and Antigravity get this skill only if `~/.config/skillsync/agents.allow` names `ios-simulator-verify`.

## Use only the simulator you made

Other sessions and people use the simulators already on the Mac. They hold their apps, data and settings. So:

- Never pass `booted` or a device name to `simctl`. If two simulators are booted, `booted` can pick the wrong one. Use the UDID that `ios-sim-verify` prints.
- Never run `xcrun simctl erase all`, `shutdown all` or `delete unavailable`. Never erase or delete a simulator you did not create.
- `ios-sim-verify` names its simulator `ios-sim-verify-<PID>`. When a run is killed before it can clean up, the next run deletes that simulator, because its PID is gone. A simulator kept with `--keep-sim` gets the name `ios-sim-verify-kept-<PID>`, and no run deletes it. It deletes no other simulator.

## Commands

| You want | Run |
|---|---|
| Build, launch, one screenshot | `ios-sim-verify --project MyApp.xcodeproj --scheme MyApp --bundle-id com.example.myapp` |
| The same with CocoaPods | `--workspace MyApp.xcworkspace` instead of `--project` |
| Light and dark screenshots | add `--appearance both` |
| A large Dynamic Type size | add `--content-size accessibility-extra-large` |
| Run the scheme's tests first | add `--test` |
| A device or iOS version | add `--device 'iPhone 16 Pro' --runtime 18.5` |
| Launch arguments | add `--launch-args '-UITestMode 1 -Name "Two words"'` |
| Screenshots in one folder | add `--screenshot-dir /tmp/shots` |
| Keep the simulator to look around | add `--keep-sim` |

It reads the same settings file as `ios-ship` (`--config <file>`, from the ios-testflight-release skill), so `ios-sim-verify --config <file>` is enough. It builds the working tree, Debug by default. The build folder is its own, and it stays for the next run, so later builds are incremental. It does not wait for a free Mac. It exits 3 and starts nothing in three cases: the load is above the CPU count, another `xcodebuild` runs, or `ios-ship` holds the shared lock. Add `--wait-busy 600` to wait. `ios-sim-verify --help` lists every flag.

| Exit | Meaning |
|---|---|
| 0 | the app ran, and the screenshots are saved |
| 1 | build, test, install or launch failed, or the app quit after launch: read the log it names |
| 2 | usage error, or an unknown device or runtime: the message lists what there is |
| 3 | busy: nothing started |

## Look at the screenshots

The run prints one `screenshot: <path>` line per PNG. Open each PNG with your agent's file or image viewer, such as the Read tool in Claude Code, and say what you see. Do not write a script to read pixels: you can see the image yourself. A file that exists only proves the command ran. Look for:

- a blank, black or white screen: the app failed to draw its first screen
- clipped, cut-off or overlapping text, mostly at the large Dynamic Type sizes
- text or icons you cannot read in dark mode, or colors that stayed light
- the screen you expected, with the data that the launch arguments asked for

## Appearance and Dynamic Type by hand

To try more than one setting, keep the simulator, change the settings and take more screenshots. Then delete the simulator:

```sh
ios-sim-verify --config <file> --keep-sim          # prints: kept simulator <UDID>
xcrun simctl ui <UDID> appearance dark             # or light
xcrun simctl ui <UDID> content_size accessibility-extra-extra-extra-large
xcrun simctl io <UDID> screenshot /tmp/shot.png
xcrun simctl shutdown <UDID>; xcrun simctl delete <UDID>
```

Dynamic Type sizes, smallest first: `extra-small`, `small`, `medium`, `large` (the default), `extra-large`, `extra-extra-large`, `extra-extra-extra-large`, then `accessibility-medium`, `accessibility-large`, `accessibility-extra-large`, `accessibility-extra-extra-large`, `accessibility-extra-extra-extra-large`. An app that does not watch for size changes keeps the old size until it launches again. So set the size before launch, as `--content-size` does, or launch the app again after you change it: `xcrun simctl terminate <UDID> <bundle ID>`, then `xcrun simctl launch <UDID> <bundle ID>`.

## Drive the UI

### Several screens: launch arguments first

To capture several screens or tabs, add a launch argument that opens each screen, and run once per screen. Launch arguments always reach the same screen, and a layout change cannot break them. It is also faster than tapping through the app. The app reads them from `ProcessInfo.processInfo.arguments`. Each `-key value` pair, such as `-screen settings`, also reaches `UserDefaults` under its key.

```sh
ios-sim-verify --config <file> --appearance both --launch-args '-demo YES -screen settings' --screenshot-dir /tmp/shots/settings
ios-sim-verify --config <file> --launch-args '-demo YES -screen settings' --content-size accessibility-extra-large --screenshot-dir /tmp/shots/settings
```

The file names hold the appearance and the size, so one folder per screen keeps every shot.

### Taps, typing, tabs, rotation and the accessibility tree

Inside Orca, use Orca's emulator commands on a kept simulator. Orca's `orca-emulator` skill lists them all. The simulator must be on the Mac that runs Orca.

```sh
ios-sim-verify --config <file> --keep-sim        # prints: kept simulator <UDID>
orca emulator attach <UDID>
orca emulator ax --device <UDID> --json          # the accessibility tree; frames are 0..1 from the top left
orca emulator tap 0.5 0.95 --device <UDID>       # the center of a frame: x + width/2, y + height/2
orca emulator type 'hello' --device <UDID>
orca emulator gesture '[{"type":"begin","x":0.5,"y":0.8},{"type":"move","x":0.5,"y":0.4},{"type":"end","x":0.5,"y":0.2}]' --device <UDID>
orca emulator rotate landscape_left --device <UDID>
orca emulator button home --device <UDID>
xcrun simctl io <UDID> screenshot /tmp/shots/after-tap.png
orca emulator kill --device <UDID>               # always, before you delete the simulator
xcrun simctl shutdown <UDID>; xcrun simctl delete <UDID>
```

1. Find the element in the `ax` output. Do not guess coordinates from a screenshot.
2. Tap the center of its frame. To switch tabs, tap the tab's button the same way.
3. Take a screenshot after each step and look at it.
4. When you are done, run `orca emulator kill --device <UDID>` first. Then shut down and delete the simulator. A helper that still runs holds the device until Orca quits.

If `tap`, `type` or `gesture` fails with `emulator_input_blocked`, Xcode's DeviceHub is open and takes the input. Quit DeviceHub. That shuts the simulator down, so attach again and launch the app again: `xcrun simctl launch <UDID> <bundle ID>`.

Outside Orca, write the steps as an XCUITest in the app's UI test target, and run it with `ios-sim-verify --test`. Do not write a Python or AppleScript script that clicks the simulator window.

## Common mistakes

- **`--project` for an app that uses CocoaPods.** The project alone lacks the pods and does not build. Use `--workspace`.
- **`xcodebuild test` against a shared simulator.** Its parallel testing also starts clones of that simulator. `--test` runs on the private simulator with parallel testing off.
- **Reading a running process as success.** `ios-sim-verify` checks that the app still has a process after `--wait` seconds (default 5), and fails if it quit. A crash report is in `~/Library/Logs/DiagnosticReports`.
- **Looking for a Simulator window.** The tool needs none. To watch, open the device window yourself. Xcode 27 has no Simulator app; the window is in `DeviceHub` (`open /Applications/Xcode.app/Contents/Applications/DeviceHub.app`).
