---
name: ios-simulator-verify
description: Use when checking that an iOS app builds, launches and renders on a simulator, taking simulator screenshots in light or dark mode or at a Dynamic Type size, running an Xcode scheme's tests on a simulator, or before you run xcrun simctl against a booted or shared simulator.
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

## Common mistakes

- **`--project` for an app that uses CocoaPods.** The project alone lacks the pods and does not build. Use `--workspace`.
- **`xcodebuild test` against a shared simulator.** Its parallel testing also starts clones of that simulator. `--test` runs on the private simulator with parallel testing off.
- **Reading a running process as success.** `ios-sim-verify` checks that the app still has a process after `--wait` seconds (default 5), and fails if it quit. A crash report is in `~/Library/Logs/DiagnosticReports`.
- **Looking for a Simulator window.** The tool needs none. To watch, open the device window yourself. Xcode 27 has no Simulator app; the window is in `DeviceHub` (`open /Applications/Xcode.app/Contents/Applications/DeviceHub.app`).
