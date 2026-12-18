# Tablet Display

Turn an Android tablet into a second screen for your Mac, over a USB-C cable.

![A Mac and an Android tablet joined by a USB-C cable. The picture and the cursor go to the tablet, and touches come back to the Mac.](docs/overview.svg)

- The tablet becomes a real extra display: drag windows onto it like onto any monitor.
- Touching the tablet works as a mouse: tap to click, drag with one finger, scroll with two.
- It works over the cable only. There is no wireless mode and no audio.

## Contents

- [What you need](#what-you-need)
- [Set up (once)](#set-up-once)
- [Start it](#start-it)
- [Use it](#use-it)
- [Stop it](#stop-it)
- [Something is wrong](#something-is-wrong)
- [Options](#options)
- [How it works](#how-it-works)
- [Known limitations](#known-limitations)

## What you need

| | |
|---|---|
| **Mac** | Apple Silicon, macOS 13 or later |
| **Tablet** | Android 8.0 or later |
| **Cable** | USB-C, one that carries data |

## Set up (once)

```mermaid
flowchart LR
    A["1. Get Tablet Display"] --> B["2. Prepare the tablet"] --> C["3. Give two permissions"] --> D["Run ./run.sh"]
```

### 1. Get Tablet Display

There are two ways. The ready build is the easy one.

#### Option A: download the ready build

You need [Homebrew](https://brew.sh). Run these in Terminal:

```bash
brew install android-platform-tools
```

```bash
curl -L -o tablet-display.zip https://github.com/RostyslavKhrinovskyi/tablet-display/releases/latest/download/tablet-display.zip
```

```bash
unzip tablet-display.zip && cd tablet-display
```

The folder has the Mac tool, the Android app and `run.sh`. Nothing needs to be built.

Download it with the `curl` command above, not in a browser. The build is not signed by Apple, so macOS
blocks a copy that a browser downloaded.

#### Option B: build it yourself

Clone this repository. You need [Homebrew](https://brew.sh) and Xcode or its Command Line Tools
(`xcode-select --install`). Then run these in Terminal:

```bash
brew install openjdk@17 android-platform-tools
```

```bash
brew install --cask android-commandlinetools
```

```bash
JAVA_HOME=$(/usr/libexec/java_home -v 17) sdkmanager --sdk_root=$HOME/Library/Android/sdk "platforms;android-34" "build-tools;34.0.0"
```

`openjdk@17` is keg-only, so it does not replace another Java you already have. `run.sh` expects the
Android SDK in `~/Library/Android/sdk`. Set `ANDROID_HOME` to use another location.

### 2. Prepare the tablet

1. Turn on **USB debugging** in the tablet's developer options.
2. Connect the tablet to the Mac with the cable and unlock it.
3. Accept the **Allow USB debugging** prompt on the tablet.

To check, run `adb devices`. The tablet must be in the list with the word `device` next to it.

### 3. Give two permissions on the Mac

Both are in **System Settings → Privacy & Security**. Turn them on for the app you run `run.sh` from
(Terminal, iTerm, …), then quit and reopen that app.

| Permission | What it is for | Without it |
|---|---|---|
| **Screen & System Audio Recording** | sending the picture to the tablet | the Mac tool stops at once and says what is missing |
| **Accessibility** | touch on the tablet | the picture works, but touches do nothing; the Mac tool says so when it starts |

## Start it

```bash
./run.sh
```

The script installs the app on the tablet, starts the Mac side and opens the app on the tablet. After a
few seconds the tablet shows an empty Mac desktop.

If you build it yourself, the script first builds whatever changed, so the first run takes longer.

### Start it with a click

To skip the terminal command, create a launcher app once:

```bash
mac/make-launcher.sh
```

It creates `~/Applications/Tablet Display.app`. Spotlight and Launchpad find it, and it can be kept in
the Dock.

- Opening it runs `run.sh` in a Terminal window, so Terminal needs the two permissions above.
- If the tool is already running, it only brings Terminal forward.
- Closing the Terminal window stops the tool.
- Run `mac/make-launcher.sh` again if the project folder moves.

## Use it

### Put the tablet in the right place

While the tool runs, a display named **Tablet** is in **System Settings → Displays**. Drag it to the
side of the Mac screen where the tablet really sits, so the mouse crosses over at the right edge.

### Choose the text size

In the same place, select **Tablet** and pick a size. macOS remembers the choice.

| Size | Result |
|---|---|
| 1752×1095 | sharpest: each pixel of the picture is one pixel of the tablet |
| smaller, such as 1512×946 | everything is bigger and the picture is faster, but a little softer |

These numbers are for a 3504×2190 tablet. The sharpest size is always half of the tablet's resolution.

### Touch

| On the tablet | On the Mac |
|---|---|
| Tap with one finger | click |
| Two quick taps | double click |
| Move one finger | drag |
| Move two fingers | scroll |

There is no right click and no pinch.

## Stop it

Press **Ctrl+C** in the terminal. The Tablet display goes away and the windows on it move back to the
Mac screen. The app on the tablet goes back to "Waiting for Mac…". Close it like any other app.

Unplugging the cable is safe. The Mac tool keeps running, and the picture comes back within a few
seconds after you plug the tablet in again.

## Something is wrong

| What you see | What to do |
|---|---|
| The script stays at `waiting for the tablet on adb...` | The Mac does not see the tablet. Unlock it, accept the **Allow USB debugging** prompt and check `adb devices`. Try another cable: some only charge. |
| The Mac tool stops at once | Screen Recording permission is missing. Turn it on, then quit and reopen the terminal app. |
| The picture works, but touches do nothing | Accessibility permission is missing. Turn it on, then quit and reopen the terminal app. |
| The tablet stays at "Waiting for Mac…" | The Mac tool is not running. Start `./run.sh` again. |
| The picture froze although the cable is fine | Wait a few seconds. The Mac tool notices that adb lost the tablet, restarts adb, and the picture comes back by itself. |
| Text is tiny | Pick a smaller size for **Tablet** in System Settings → Displays. |
| Text is soft | Pick the sharpest size (half of the tablet's resolution). |
| Smooth gradients show bands | Raise the bitrate: `./run.sh --bitrate 30`. |
| The fps reading is 0 | Nothing on the screen is changing. This is expected. |
| More than one Android device is connected | Set `ANDROID_SERIAL` to the tablet's serial from `adb devices`. |

## Options

Options after `./run.sh` go to the Mac tool, for example `./run.sh --bitrate 30 --fps 120`.

| Option | Default | |
|---|---|---|
| `--no-hidpi` | | plain 1x display at the tablet's full resolution (tiny text, no size choices) |
| `--cursor-in-video` | | draws the cursor into the picture instead of sending it separately (slower cursor) |
| `--bitrate MBPS` | 20 | H.264 average bitrate |
| `--fps N` | 60 | capture and display refresh rate |
| `--size WxH` | from `adb shell wm size` | display size in pixels |
| `--port N` | 27183 | TCP port. The app always uses 27183. |
| `--dump FILE --seconds N` | | writes N seconds of the stream to a `.h264` file instead of serving it |

## How it works

```mermaid
flowchart LR
    subgraph Mac
        direction TB
        VD["Virtual display<br/>(CGVirtualDisplay)"] --> CAP["Screen capture<br/>(ScreenCaptureKit)"] --> ENC["H.264 encoder<br/>(VideoToolbox)"]
        CUR["Mouse position<br/>and cursor image"]
        EV["Mouse and scroll<br/>events"]
    end
    subgraph USB["USB-C cable"]
        TCP["One TCP connection<br/>127.0.0.1:27183<br/>through adb reverse"]
    end
    subgraph Tablet
        direction TB
        DEC["H.264 decoder<br/>(MediaCodec)"] --> SCR["Screen, with the<br/>cursor drawn on top"]
        TOUCH["Touches"]
    end
    ENC -- video --> TCP
    CUR -- cursor --> TCP
    TCP --> DEC
    TOUCH -- touches --> TCP
    TCP --> EV
```

The Mac creates a virtual display, captures it and sends it as H.264 video. The tablet decodes the
video and shows it. The cursor travels separately from the video, so it stays fast. Touches travel
back on the same connection and become ordinary mouse events on the Mac.

Every 5 seconds `run.sh` prints one stats line from each side: lines that start with `[HH:MM:SS]` come
from the Mac, and lines with `TabletDisplay` come from the tablet.

<details>
<summary><b>Technical details</b></summary>

- **Mac** (`mac/Sources`, built by `mac/build.sh` with `swiftc`): creates a HiDPI virtual display with
  several sizes and captures only that display, without the cursor. The stream has the size the display
  is drawn at, but never more than the tablet's pixels: 3504×2190 at 1752×1095 and larger, 3024×1892 at
  1512×946. When the size changes in System Settings, the stream follows. It encodes H.264 Main profile
  with no B-frames, in real-time mode, using low-latency rate control when available. At most 2 frames
  are in the encoder at once; while it is busy, only the newest captured frame waits and older ones are
  skipped. A keyframe comes at least every 2 s and also whenever the tablet connects or asks for one.
  When the picture stops changing, the last frame is encoded up to 3 more times, so still text reaches
  full quality instead of staying at the quality of the last moving frame.
- **Cursor**: the Mac reads the mouse position 250 times a second and sends it on its own, together with
  the cursor image whenever that changes. The tablet draws the cursor over the picture, so it does not
  wait for capture, encoding and decoding.
- **Wire format**: each message is `[u32 big-endian payload length][u8 type][payload]`. Types: 0 video
  frame and 1 video keyframe (Annex-B, SPS and PPS in front of every keyframe), 2 cursor position,
  3 cursor image, 4 stream size. The tablet sends one byte back per video frame (`0x01`, ack) and `0x02`
  to ask for a keyframe. It also sends `0x03` touch (`[u8 phase][u16 x][u16 y]`) and `0x04` scroll
  (`[i16 dx][i16 dy]`), with positions in 1/65535 of the screen.
- **Touch**: the tablet holds a press back until the finger moves, lifts or 80 ms pass, so that two
  fingers landing one after the other scroll without clicking first. The Mac posts ordinary mouse and
  scroll events, so the cursor follows the finger through the normal cursor path. If the tablet
  disconnects with a finger down, the Mac releases the button.
- **Backpressure**: the Mac counts frames sent but not yet acked by the tablet. When 3 or more are
  outstanding it drops frames instead of queueing them, then resumes with a keyframe once the tablet
  catches up. So latency cannot pile up in the adb/USB pipe. This uses acks from the tablet rather than
  the local socket queue, because adb buffers data out of the Mac socket's sight.
- **Tablet** (`android/`, Kotlin): connects, waits for a keyframe, and decodes with `KEY_LOW_LATENCY`,
  realtime priority, the maximum operating rate (so the decoder runs at full clock) and the Qualcomm
  low-latency vendor keys, which other decoders ignore. Each decoded frame is rendered at once, without
  waiting for timestamps. A stream with the screen's own size goes straight from the decoder to the
  screen. A smaller stream is enlarged by an OpenGL ES shader (`GlScaler.kt`) with a bicubic filter:
  sharper than plain stretching, but never as crisp as the pixel-exact size. The decoder is told the
  stream is BT.709, because without that Android guesses BT.2020 for pictures this large and shows
  oversaturated colours. The app asks for the fastest refresh rate that the tablet's own display
  setting allows. If the decoder fails or stalls for 1 s, the app recreates it and asks for a keyframe.
- **Reconnecting**: after the cable is unplugged, the Mac tool sets `adb reverse` up again when the
  tablet returns, and the app retries four times a second. If adb on the Mac loses the tablet while it
  is still on USB, the Mac tool notices within a couple of seconds and restarts the adb server.

</details>

<details>
<summary><b>Reading the stats</b></summary>

The Mac line ends with `ms: capture … encode … to-tablet …`, the average time a frame spends waiting
for capture, in the encoder, and between leaving the Mac and the tablet accepting it into the decoder.
The tablet line ends with `decode … ms`. On an M1 Max with a 3504×2190 tablet, with the whole screen moving,
that is about 0 + 36 + 4 + 9 ms at about 54 fps at 1752×1095, and about 0 + 18 + 4 + 8 ms at about
58 fps at 1512×946. Add one frame for capture timing and one refresh for display. The cursor skips all
of this except the trip to the tablet and the display refresh.

</details>

## Known limitations

- `CGVirtualDisplay` is a private macOS API and may break after a macOS update.
- The screen only updates when something on it changes, so the fps reading drops to 0 on a static
  desktop. That is expected.
- At 3504×2190 the Mac's H.264 encoder runs close to its limit: about 54 fps under motion, not a
  steady 60. Sizes below 1752×1095 have fewer pixels and encode faster.
- Only the cursor is fast. Windows being dragged, hover effects and typed text arrive at the speed of
  the picture, so a dragged window trails a little behind the cursor.
- Touch is a mouse, not a touchscreen: there is no right click, pinch or other multi-finger gesture.
  What is under the finger moves at the speed of the picture, so it trails the finger a little.
- The tablet cannot tell when macOS hides the cursor (some video players and games do), so it keeps
  showing it. `--cursor-in-video` avoids that.
- The tablet runs at 120 or 144 Hz only if its own display setting allows that rate.
- H.264 at 20 Mbps can show banding on smooth gradients, like some wallpapers. Raise `--bitrate` if
  the USB link allows it.
- One tablet at a time. If several adb devices are connected, set `ANDROID_SERIAL`.

## License

MIT, see [LICENSE](LICENSE).
