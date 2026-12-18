# Instructions for AI agents

This file tells an AI coding agent how to install and start Tablet Display for a user.
[README.md](README.md) is the guide for people and has more detail.

Tablet Display makes an Android tablet a second screen for a Mac over a USB-C cable. `./run.sh` builds
both sides, installs the Android app with adb and starts the Mac tool.

## Rules

- Work through the steps in order. Run each check first and skip a step whose check already passes.
- Some steps only the user can do. They are marked **USER**. Tell the user exactly what to do, then
  wait until they say it is done. Do not try to do these steps yourself.
- `./run.sh` does not return while the display is on. Start it as a background process and read its
  output. Do not wait for it to finish.
- Do not change system settings, and do not kill adb or other processes that you did not start.

## Step 1: Check the machine

```bash
uname -m && sw_vers -productVersion
```

It must print `arm64` and a version of 13 or later. If not, stop and tell the user that this Mac is
not supported.

## Step 2: Install the tools

Ask the user which they want, and suggest the first:

- **Ready build.** Only `brew` and `adb` from the table below are needed. Download and unpack it, then
  do the remaining steps in the unpacked `tablet-display` folder:
  ```bash
  curl -L -o tablet-display.zip https://github.com/RostyslavKhrinovskyi/tablet-display/releases/latest/download/tablet-display.zip && unzip tablet-display.zip
  ```
- **Build from source.** Everything in the table below is needed. Use this when the user wants to
  change the code.

| Check | Passes when | If it fails |
|---|---|---|
| `xcrun -f swiftc` | prints a path | **USER** runs `xcode-select --install` and finishes the dialog |
| `command -v brew` | prints a path | **USER** installs Homebrew from https://brew.sh |
| `/usr/libexec/java_home -v 17` or `ls /opt/homebrew/opt/openjdk@17` | either one succeeds | `brew install openjdk@17` |
| `command -v adb` | prints a path | `brew install android-platform-tools` |
| `ls ~/Library/Android/sdk/platforms/android-34 ~/Library/Android/sdk/build-tools/34.0.0` | both exist | install the Android SDK, see below |

To install the Android SDK:

```bash
brew install --cask android-commandlinetools
```

```bash
JAVA_HOME=$(/usr/libexec/java_home -v 17 2>/dev/null || echo /opt/homebrew/opt/openjdk@17/libexec/openjdk.jdk/Contents/Home) sdkmanager --sdk_root=$HOME/Library/Android/sdk "platforms;android-34" "build-tools;34.0.0"
```

`sdkmanager` may ask to accept the Android SDK licences. That is the user's decision: **USER** runs
the command in their own terminal and answers the question.

If the SDK is in another folder, set `ANDROID_HOME` to it before `./run.sh`. `run.sh` writes that
path to `android/local.properties` on the first run only, so delete that file if the path changes.

## Step 3: Connect the tablet

**USER** does all of this:

1. Turn on USB debugging in the tablet's developer options.
2. Connect the tablet to the Mac with a USB-C cable that carries data, and unlock the tablet.
3. Accept the "Allow USB debugging" prompt on the tablet.

Check:

```bash
adb devices
```

| Output | Meaning |
|---|---|
| one line that ends in `device` | ready |
| `unauthorized` | the user has not accepted the prompt on the tablet |
| no device lines | cable, port or USB debugging; ask the user to replug and check the tablet |
| more than one device | ask which one is the tablet, then export `ANDROID_SERIAL` with its serial |

## Step 4: Permissions

The Mac tool needs two permissions in **System Settings → Privacy & Security**:

- **Screen & System Audio Recording**: required. Without it the tool exits.
- **Accessibility**: needed for touch. Without it the picture works and touches do nothing.

macOS gives a permission to the app that started the process. That is the app you run commands in:
the user's terminal, or the app that hosts you. You cannot know which until the tool runs, so go to
step 5 and come back here if its output names a missing permission.

When a permission is missing, **USER** turns it on for that app, then quits and reopens the app.
If that app is the one that hosts you, your session ends when it restarts. In that case, ask the user
to run `./run.sh` in their own terminal and to give the permissions to that terminal instead.

## Step 5: Start

From the project folder, in the background:

```bash
./run.sh
```

From source, the first run builds the Mac tool and the Android app, and can take a few minutes. The
ready build starts at once. Read the output:

| Output | Meaning |
|---|---|
| `building Mac tool...`, `building Android app...` | building; wait |
| `waiting for the tablet on adb...` and nothing after it | adb does not see the tablet; go to step 3 |
| `Screen Recording permission is missing.` | the tool has exited; go to step 4, then start again |
| `Accessibility permission is missing` | the picture works, touch does not; go to step 4 |
| `virtual display N created` | the Mac has the new display |
| `tablet connected` | the tablet app is connected |
| a line with `capture … fps \| sent … fps` every 5 seconds | running |

It works when the output has `tablet connected` and the stats lines keep coming. A `sent` value of 0
is normal while nothing on the screen changes. Ask the user to confirm that the tablet shows a Mac
desktop.

## Step 6: Tell the user what is next

- A display named "Tablet" is now in System Settings → Displays. The user can drag it to the side
  where the tablet sits and choose a text size there.
- To stop, send Ctrl+C (SIGINT) to `run.sh`. Do not use SIGKILL: on SIGINT the tool removes the
  virtual display cleanly.
- Offer to run `mac/make-launcher.sh`. It creates `~/Applications/Tablet Display.app`, which starts
  the tool with a click. It runs `run.sh` in Terminal, so Terminal then needs the two permissions.

## Working on the code

- Mac side: Swift in `mac/Sources`, built by `mac/build.sh` with `swiftc` into `mac/.build/tabletdisplay`.
- Tablet side: Kotlin in `android/`, built with `./gradlew assembleDebug` and JDK 17.
- `./run.sh` rebuilds whichever side has changed files, so run it again after an edit.
- `./package.sh` builds both sides and writes `dist/tablet-display.zip`, the ready build that is
  attached to a GitHub release. In that folder there are no sources, so `run.sh` builds nothing.
- Arguments after `./run.sh` go to the Mac tool. The README lists them under "Options".
- There are no automated tests. To check the Mac side without a tablet connection, write a few seconds
  of video to a file: `mac/.build/tabletdisplay --size 3504x2190 --dump out.h264 --seconds 3`.
