# MA3 Touch

Touchscreen support for **grandMA3 onPC** on touchscreen Macs running macOS 27 or later.

macOS 27 only delivers screen touches to apps built for it. grandMA3 onPC isn't yet, so out of the box only single taps work. MA3 Touch sits invisibly on top of the grandMA3 window, reads your touches, and replays them as the mouse input grandMA3 already understands.

**It works, but it's a band-aid.** MA3 Touch is a workaround until grandMA3 onPC supports touch on the Mac natively. It isn't a perfect solution; see [Known limits](#known-limits) for what it can't do.

MA3 Touch is an independent tool. It is not made by, affiliated with, or supported by MA Lighting. It does not connect to or modify grandMA3.

## Gestures

| Gesture | What it does in grandMA3 |
|---|---|
| Tap | Click |
| Press and drag | Drag: faders, encoders, lasso, swipey menus |
| Two-finger drag | Scroll inside a window; pan a layout; move pools sideways |
| Pinch | Zoom |
| Three-finger drag | Scroll the user-defined area |
| Two-finger tap | Edit the object under the first finger |
| Hold one finger, tap with another | Edit the held object (console style) |

The trackpad and mouse keep working as normal.

## Requirements

- A Mac with a touchscreen and Apple silicon, running macOS 27 or later
- grandMA3 onPC (tested with 2.5.1.1)

## Install

There are two ways to get the app: download it, or build it yourself.

### Option A: Download

1. Go to the [Releases page](https://github.com/ianspeterson/ma3-touch/releases/latest) and download `MA3Touch-<version>-unsigned.zip`.
2. Double-click the zip to unpack it, and move **MA3 Touch** to your **Applications** folder.
3. Open it from Applications. macOS will say it can't verify the app, because it isn't signed with an Apple Developer ID. Click **Done**, then open **System Settings → Privacy & Security**, scroll down, and click **Open Anyway** next to MA3 Touch. Confirm, and it opens. You only do this once per version.
4. Continue with [Grant permission](#grant-permission).

### Option B: Build it yourself

You need the **macOS 27 SDK**. Installing the Command Line Tools is enough; you don't need all of Xcode.

1. Open **Terminal**.
2. If you haven't installed the Command Line Tools, run this and follow the prompts:
   ```bash
   xcode-select --install
   ```
3. Download the code and build it:
   ```bash
   git clone https://github.com/ianspeterson/ma3-touch.git
   cd ma3-touch
   ./build.sh
   ```
4. When it finishes, `MA3Touch.app` is in the `ma3-touch` folder. Move it to your **Applications** folder and open it from there. An app you built yourself opens without the "can't verify" warning.
5. Continue with [Grant permission](#grant-permission).

If the build says it needs the macOS 27 SDK, update the Command Line Tools in **System Settings → General → Software Update**, or install the latest Xcode.

### Grant permission

1. When MA3 Touch asks, open **System Settings → Privacy & Security → Device Control and Data Access** and switch on **MA3 Touch**. On some macOS versions this list is called **Accessibility**.
2. A hand icon appears in the menu bar. Open grandMA3 onPC and touch the screen.

MA3 Touch needs that permission to send clicks and scrolls to grandMA3. It only acts while grandMA3 is the app in front. It does not record your screen or your keystrokes.

**After updating** to a new version, macOS forgets the permission: remove MA3 Touch from the Device Control list with **−**, then add it again with **+**.

## Menu

Click the hand icon in the menu bar.

- **Enabled**: turn the bridge on or off.
- **Start at login**: needs the app to be in Applications.
- **Console-style scroll**: two fingers scroll like the console. Turn it off to send mouse-wheel steps instead, which adds scroll direction and speed options.
- **Hold + tap to edit**: hold an object with one finger and tap with another to edit it.
- **Turn off macOS touch gestures in grandMA3**: see below.
- **Invert pinch zoom**
- **Troubleshooting**: show the touch area, show touch points, detailed log, open the log.

### macOS touch gestures

macOS keeps three- and four-finger touches for its own gestures (Mission Control, App Exposé, switching Spaces and so on), so grandMA3 never sees them. While grandMA3 is the app in front, MA3 Touch switches those gestures off. It puts each one back exactly as you had it when you switch to another app, turn MA3 Touch off, or quit it. Your original settings are saved first, so they are restored at the next launch if MA3 Touch ever crashes.

## Troubleshooting

- **Nothing happens when I touch grandMA3.** Check the hand icon menu. If it says "needs permission", redo step 3 of Install. grandMA3 must be the app in front.
- **Three-finger scroll does nothing.** Check that **Turn off macOS touch gestures in grandMA3** is ticked. In grandMA3, the user-defined area must be larger than the screen for this gesture to scroll anything.
- **Touches land in the wrong place or get stuck.** Turn on **Troubleshooting → Detailed log**, repeat the problem, then **Open log**. The log is at `~/Library/Logs/MA3Touch.log`.

## Known limits

Gestures that don't work:

- **Window resize** (hold the title bar, tap elsewhere with a second finger).
- **Partition** (two fingers either side of a divider to move it).

Dragging with one finger still works wherever a mouse drag does, so you can drag a window corner or a divider directly.

Other limits:

- Tested on one Mac with its built-in display. External touch displays and several grandMA3 windows are untested.
- One finger controls one thing at a time; you can't move two faders at once.
- To tell trackpad use from screen touches, MA3 Touch reads an undocumented part of macOS. A macOS update could break that.
- The proper fix is native touch support in grandMA3 onPC. If you want that, ask MA Lighting for it.

## Build options

[Install → Option B](#option-b-build-it-yourself) covers a normal build. `./build.sh` makes an ad-hoc signed `MA3Touch.app` and a zip in `dist/`. For a release signed with your Apple Developer ID, and optionally notarized:

```bash
DEVELOPER_ID="Developer ID Application: Your Name (TEAMID)" NOTARY_PROFILE=your-profile ./build.sh
```

Set `VERSION` and `BUNDLE_ID` to change the version number and bundle identifier. `DEV=1 ./build.sh` makes a development build whose permission survives rebuilds; don't distribute those.

## How it works

- A transparent panel covers each grandMA3 window. One gesture recognizer reads raw touches from it.
- Touches become mouse events posted through the system, each preceded by a real pointer move.
- The panel lets input through while it sends a press, drag or scroll, so those events reach grandMA3 and not the panel.
- While a finger rests, the panel stays solid so a second finger can be seen. Once the finger moves, the touch is treated as a drag.
- Two-finger scroll uses grandMA3's documented mouse equivalent: hold the left and right buttons and move. Three fingers add the Option key.
