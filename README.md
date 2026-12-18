# Tablet Display

Uses an Android tablet as an extended second display for a Mac, over a USB-C cable.
The picture goes Mac → tablet and touches on the tablet act as the mouse. There is no audio and no
wireless mode.

```
Mac: CGVirtualDisplay → ScreenCaptureKit → VideoToolbox H.264 ─┬→ TCP 127.0.0.1:27183
     mouse position and cursor image ─────────────────────────┘      │ adb reverse (USB)
Tablet: TCP 127.0.0.1:27183 → MediaCodec (video/avc) → SurfaceView, cursor drawn on top
        touches → same connection → Mac posts mouse and scroll events
```

## Requirements

- An Apple Silicon Mac with macOS 13 or later, and Xcode or the Command Line Tools (`swiftc`).
- JDK 17: `brew install openjdk@17`. It is keg-only, so it does not replace another Java.
- The Android SDK with platform 34 and build-tools 34:
  ```
  brew install --cask android-commandlinetools
  JAVA_HOME=$(/usr/libexec/java_home -v 17) sdkmanager --sdk_root=$HOME/Library/Android/sdk "platforms;android-34" "build-tools;34.0.0"
  ```
  `run.sh` expects the SDK in `~/Library/Android/sdk`. Set `ANDROID_HOME` to use another location.
- adb (`brew install android-platform-tools`).
- An Android 8.0+ tablet with USB debugging on and this Mac authorized. Check with `adb devices`.

## One-time setup

1. **Screen Recording permission.** Open System Settings → Privacy & Security → Screen & System Audio
   Recording and turn on the app you run `run.sh` from (Terminal, iTerm, …). Quit and reopen that app.
   Without this permission the Mac tool stops at once and says what is missing.
2. **Accessibility permission** (for touch). In System Settings → Privacy & Security → Accessibility,
   turn on the same app, then quit and reopen it. Without this permission the picture still works, but
   touches on the tablet do nothing, and the Mac tool says so when it starts.
3. **Tablet.** Connect it with the USB-C cable, unlock it, and accept the "Allow USB debugging" prompt.
4. **Arrange displays** (optional). Once the tool is running, a display named "Tablet" appears in
   System Settings → Displays. Drag it to the side of the Mac screen where the tablet sits.
5. **Text size** (optional). In the same place, select "Tablet" and pick a size. The display is HiDPI,
   so every size is drawn at double resolution. 1752×1095 is pixel-exact and the sharpest. Smaller sizes
   such as 1512×946 make everything bigger. They have fewer pixels than the tablet, so the tablet
   enlarges them with a bicubic filter: sharper than plain stretching, but never as crisp as 1752×1095.
   They are also faster, because there is less to encode. macOS remembers the choice.

## Run

```
./run.sh
```

The script builds whatever changed, installs the app, sets up `adb reverse`, starts the Mac tool and
opens the app on the tablet. Every 5 seconds it prints one stats line from each side: lines that start
with `[HH:MM:SS]` come from the Mac, and lines with `TabletDisplay` come from the tablet.

To start it with a click instead, create a launcher app once:

```
mac/make-launcher.sh
```

It creates `~/Applications/Tablet Display.app`, which Spotlight and Launchpad find and which can be kept
in the Dock. Opening it runs `run.sh` in a Terminal window, so Terminal needs the Screen Recording
permission. If the tool is already running, it only brings Terminal forward. Closing the window stops it.
Run `mac/make-launcher.sh` again if the project folder moves.

Options go to the Mac tool:

| Option | Default | |
|---|---|---|
| `--no-hidpi` | | plain 1x display at the tablet's full resolution (tiny text, no size choices) |
| `--cursor-in-video` | | draws the cursor into the picture instead of sending it separately (slower cursor) |
| `--bitrate MBPS` | 20 | H.264 average bitrate |
| `--fps N` | 60 | capture and display refresh rate |
| `--size WxH` | from `adb shell wm size` | display size in pixels |
| `--port N` | 27183 | TCP port. The app always uses 27183. |
| `--dump FILE --seconds N` | | writes N seconds of the stream to a `.h264` file instead of serving it |

Stop it with **Ctrl+C**. The virtual display goes away and windows on it move back to the Mac screen.
The app on the tablet goes back to "Waiting for Mac…". Close it like any other app.

Unplugging the cable is safe. The Mac tool keeps running and sets `adb reverse` up again when the
tablet returns. The app retries four times a second and the picture comes back within a few seconds.

Sometimes adb on the Mac loses the tablet although the cable is fine and the tablet is still on USB.
The Mac tool notices this within a couple of seconds, restarts the adb server and the picture comes
back by itself.

## How it works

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
- **Touch**: one finger is the left mouse button: a tap is a click, two quick taps a double click, and
  a moving finger a drag. Two fingers scroll. The tablet holds a press back until the finger moves,
  lifts or 80 ms pass, so that two fingers landing one after the other scroll without clicking first.
  The Mac posts ordinary mouse and scroll events, so the cursor follows the finger through the normal
  cursor path. If the tablet disconnects with a finger down, the Mac releases the button.
- **Backpressure**: the Mac counts frames sent but not yet acked by the tablet. When 3 or more are
  outstanding it drops frames instead of queueing them, then resumes with a keyframe once the tablet
  catches up. So latency cannot pile up in the adb/USB pipe. This uses acks from the tablet rather than
  the local socket queue, because adb buffers data out of the Mac socket's sight.
- **Tablet** (`android/`, Kotlin): connects, waits for a keyframe, and decodes with `KEY_LOW_LATENCY`,
  realtime priority, the maximum operating rate (so the decoder runs at full clock) and the Qualcomm
  low-latency vendor keys, which other decoders ignore. Each decoded frame is rendered at once, without
  waiting for timestamps. A stream with the screen's own size goes straight from the decoder to the
  screen. A smaller stream is enlarged by an OpenGL ES shader (`GlScaler.kt`). The decoder is told the
  stream is BT.709, because without that Android guesses BT.2020 for pictures this large and shows
  oversaturated colours. The app asks for the fastest refresh rate that the tablet's own display
  setting allows. If the decoder fails or stalls for 1 s, the app recreates it and asks for a keyframe.

## Reading the stats

The Mac line ends with `ms: capture … encode … to-tablet …`, the average time a frame spends waiting
for capture, in the encoder, and between leaving the Mac and the tablet accepting it into the decoder.
The tablet line ends with `decode … ms`. On an M1 Max with a 3504×2190 tablet, with the whole screen moving,
that is about 0 + 36 + 4 + 9 ms at about 54 fps at 1752×1095, and about 0 + 18 + 4 + 8 ms at about
58 fps at 1512×946. Add one frame for capture timing and one refresh for display. The cursor skips all
of this except the trip to the tablet and the display refresh.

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

## Related projects

[Side Screen](https://github.com/tranvuongquocdat/SideScreen) does the same with a Mac app, Wi-Fi mode
and H.265. This project is a smaller command-line tool that focuses on low latency over USB.

## License

MIT, see [LICENSE](LICENSE).
