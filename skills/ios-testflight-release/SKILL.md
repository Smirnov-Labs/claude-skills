---
name: ios-testflight-release
description: Use when uploading an iOS build to TestFlight, adding a build to a TestFlight group or setting its What to Test text, waiting for App Store Connect to process a build, or when xcodebuild -exportArchive fails on rsync or altool leaves a process running after an upload.
---

# iOS TestFlight release

Two commands do a release. `ios-ship` archives a clean snapshot of HEAD, checks the IPA and uploads it. `ios-asc` waits for Apple to process the build, adds it to a TestFlight group and sets What to Test. Each wait is one blocking call, so an agent spends one tool call, not fifteen `sleep` calls.

Both commands are in this skill's `bin/`. skillsync puts them on PATH. In a plugin install, call them by full path from this skill's directory. Codex and Antigravity get this skill only if `~/.config/skillsync/agents.allow` names `ios-testflight-release`.

## Run the release in a fresh, small session

A release is a few long commands and almost no judgment. Do not run it at the end of a long coding session, where the context is large and every turn is expensive. Give it to a fresh session on a smaller, faster model. In Claude Code, that is a Sonnet subagent. In Codex, it is a new `codex exec` session, and in Gemini or Antigravity, a new agent. Use this brief:

```text
Ship one build of the iOS app to TestFlight with ios-ship and ios-asc (see the
ios-testflight-release skill).
Checkout: <path>. Config: <path to the .env file>. Version <x.y>, build <n>.
What to Test: <text>.
1. In the checkout, run: ios-ship --config <config> --version <x.y> --build <n>
   --what-to-test '<text>'. It can run for more than 10 minutes: run it in the
   background, or with the longest timeout your tool allows.
   Exit 3 means the Mac is busy and nothing started: run it again with --wait-busy 600.
   Exit 5 means Apple is still processing: run the `ios-asc finish` command it prints.
   Any other non-zero exit: stop and report.
2. Report: version and build, commit, upload time, processing state, group, the What
   to Test text that App Store Connect now has, and the scratch folder. If a step
   failed, say which step, give its error lines and the log path.
Rules: change nothing in the repo (no edits, commits, pushes or build-number bumps).
Internal group only. Never print the config file or the .p8 key. Do not run other
xcodebuild commands while ios-ship runs.
```

## Set up once

1. Make an App Store Connect API team key (Users and Access, Integrations). Save the `.p8` file as `~/.appstoreconnect/private_keys/AuthKey_<KEY_ID>.p8`, mode 600. You can download it only once.
2. Write the settings to a file outside the repo, because it names the key. The file is read as `KEY=VALUE` lines, never run as a script:

```sh
# ~/.config/ios-ship/myapp.env
ASC_KEY_ID=ABC123DEFG
ASC_ISSUER_ID=00000000-0000-0000-0000-000000000000
# ASC_KEY_FILE=~/keys/AuthKey_ABC123DEFG.p8     # only if the key is somewhere else
IOS_PROJECT=MyApp.xcodeproj                     # or IOS_WORKSPACE=MyApp.xcworkspace
IOS_SCHEME=MyApp
IOS_BUNDLE_ID=com.example.myapp
IOS_APP_ID=1234567890                           # App Store Connect > App Information > Apple ID
IOS_TEAM_ID=ABCDE12345
IOS_GROUP=Internal Testers                      # an internal TestFlight group
# IOS_SIGNING=manual and IOS_EXPORT_OPTIONS=~/myapp-export.plist for your own profiles
# IOS_PREPARE=pod install                       # runs in the snapshot before the build
# IOS_CI_WORKFLOW=ios.yml                       # refuse unless this workflow is green on HEAD
```

A flag beats the file, and the file beats the environment. `ios-asc` signs its tokens with the Python `cryptography` package if it is there, and in pure Python if not, so a stock `python3` works.

## Before you ship

- [ ] `Info.plist` has `ITSAppUsesNonExemptEncryption` (`false` unless the app uses non-exempt encryption). Without it, TestFlight holds every build until someone answers the export compliance question by hand. `ios-ship` warns when the key is missing.
- [ ] The build number is bumped in every target and every configuration: the app, its extensions and any watch app. App Store Connect refuses a build number it already has for that version. `ios-ship` checks the targets of the configuration it archives. Check the others with `grep -h 'CURRENT_PROJECT_VERSION =' *.xcodeproj/project.pbxproj | sort | uniq -c`.
- [ ] The bump is committed and pushed, and CI is green on that commit. Set `IOS_CI_WORKFLOW` and `ios-ship` checks the CI for you.

## Commands

| You want | Run |
|---|---|
| Check everything, build nothing | `ios-ship --config <file> --dry-run` |
| Archive, check and upload | `ios-ship --config <file>` |
| Upload, then wait, add to the group and set What to Test | `ios-ship --config <file> --what-to-test 'Try the new export screen'` |
| Assert the version and build | add `--version 1.4 --build 57` |
| Wait out a busy Mac | add `--wait-busy 600` |
| The newest upload | `ios-asc latest --config <file>` |
| One build's state | `ios-asc status --config <file> --build 57` |
| Block until Apple has processed it | `ios-asc wait --config <file> --build 57` |
| Add to the group and set What to Test | `ios-asc finish --config <file> --build 57 --what-to-test-file notes.txt` |

`ios-asc` reads iOS builds only. `ios-asc wait` and `finish` stop at `--timeout` (540 s by default), which fits a 10-minute tool limit. On exit 5, run the same command again. `--help` on either command lists every flag.

| Exit | ios-ship | ios-asc |
|---|---|---|
| 0 | uploaded, and finished if `--what-to-test` was given | done |
| 1 | archive, export, IPA check or upload failed: read the log it names | build not found |
| 2 | refused or usage error: the message says which check | refused or usage error |
| 3 | busy (load, another xcodebuild, or the lock): nothing started | API or network error |
| 4 | from `ios-asc finish` | Apple marked the build FAILED or INVALID |
| 5 | uploaded, still processing: run the `ios-asc finish` it prints | still processing at `--timeout` |

## What ios-ship does for you

- **Builds HEAD, never the working tree.** It exports HEAD and its submodules with `git archive` into a scratch folder and builds there. Edits made during the archive cannot get into the build. It refuses a dirty tree (`--allow-dirty` ships HEAD anyway) and a commit no remote branch has (`--allow-unpushed`).
- **Uses the system rsync.** Homebrew's rsync breaks `xcodebuild -exportArchive`. `ios-ship` puts a folder with a link to `/usr/bin/rsync` first on PATH and leaves the other Homebrew tools alone.
- **Runs one build at a time.** It refuses when the 1-minute load is above the CPU count (`--max-load`), when another `xcodebuild` runs, or when another `ios-ship` or `ios-sim-verify` holds the shared lock.
- **Signs two ways.** Cloud-managed signing passes the API key to `xcodebuild` (`-allowProvisioningUpdates -authenticationKeyPath ...`). Manual signing uses the project's profiles and your export options plist.
- **Checks the IPA before upload.** It must be signed for distribution, have an App Store profile (`beta-reports-active` true, `get-task-allow` false, no device list), and carry the bundle ID, version and build in the app and in every extension.
- **Cleans up after altool.** altool leaves a `log stream` process running in the folder it ran from. `ios-ship` runs altool only in its scratch folder, then stops the `log stream ... altool` processes that have that folder open, and no others. It never uses `pkill`. INT or TERM stops a running archive, export or upload, and releases the lock.
- **Keeps the key in one place.** altool finds the key through a link in the scratch folder. The key is never copied or printed.

## Common mistakes

- **A `sleep` loop to wait for processing.** Run `ios-asc wait` or `finish`. Each is one call.
- **Adding the build to a group with `GET` or `POST /v1/builds/{id}/betaGroups`.** Apple answers 403 for team keys. `ios-asc` posts to `/v1/betaGroups/{id}/relationships/builds`, and checks membership by filtering the builds list.
- **An external group by accident.** External testers see a build only after Beta App Review. `ios-asc finish` refuses an external group unless you pass `--allow-external`. With that flag, it also submits the build for review when Apple asks for one.
- **Expiring old builds to clean up.** You cannot undo an expiry, and it takes the build away from every tester. Upload a newer build instead. TestFlight builds expire by themselves after 90 days.
- **Retrying with other signing settings after a failure.** Read the log that `ios-ship` names first. Do not edit the project to get past a check.
- **App Store review.** This skill ends at TestFlight. Submit for App Store review in App Store Connect.
