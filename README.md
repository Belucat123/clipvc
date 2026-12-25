# clipvc

A small Mac menu bar app that saves the last 30 seconds of your Discord call as an MP3 when you press a hotkey.

It records everything your Mac plays plus your microphone, so clips have both sides of the conversation. By default it only listens while you're in a Discord voice call.

![The clipvc window, with a list of clips and a waveform being cropped](docs/window.png)

## Features

- **Hotkey clipping:** press ⌃⌥C anywhere, even in a full-screen game. You can change the hotkey.
- **Only during Discord calls:** starts within a second or so of joining and stops about 5 seconds after you leave. Turn this off to listen all the time.
- **Your voice and theirs:** mixes system audio and your mic. You can pick the mic or turn it off.
- **Crop:** drag the handles on the waveform and save the part you want as a new clip. The original isn't changed.
- **Share:** use the Mac share menu, copy a clip and paste it into a chat, or drag it out of the list.
- **Always there:** starts when you log in and restarts itself if it crashes.

## Requirements

- A Mac with Apple silicon.
- macOS 15 or later. It has only been tested on macOS 27, so please open an issue if it doesn't work on yours.
- The Discord desktop app, for call detection. Discord in a web browser isn't detected.

## Install

### Build it yourself (recommended)

You need Apple's command line tools and [Homebrew](https://brew.sh). Full Xcode isn't needed.

```bash
xcode-select --install   # skip if you already have them
brew install lame mpg123
git clone https://github.com/Belucat123/clipvc.git
cd clipvc
./build.sh
./install.sh
```

`install.sh` puts the app in `~/Applications` and sets it to start at login.

### Download the app

1. Download `clipvc.zip` from the [latest release](https://github.com/Belucat123/clipvc/releases/latest) and unzip it.
2. Move `clipvc.app` to your Applications folder and open it.
3. The app isn't notarized by Apple, so macOS will block it the first time. If you're happy to run it, go to **System Settings > Privacy & Security** and click **Open Anyway**.
4. To start it at login, add it in **System Settings > General > Login Items**.

The download doesn't restart itself after a crash. Use the build steps above if you want that.

### Permissions

macOS asks for two things. Click **Allow** on both:

- **System audio recording**, to hear what your Mac plays.
- **Microphone**, to include your voice.

After you rebuild or update the app, macOS may ask again.

## Use

1. Join a Discord call. The waveform icon in the menu bar is dimmed when clipvc isn't listening and solid when it is.
2. Press **⌃⌥C** (Control + Option + C) when something good happens.
3. The MP3 is saved in `~/Music/clipvc`.

To crop or share, open clipvc again or choose **Open clipvc…** from the menu bar icon. In the window:

| Key | Action |
|---|---|
| Space | Play or pause the selected part |
| ⌘S | Save the selected part as a new clip |
| Delete | Move the clip to the Trash |

The menu bar icon also has the hotkey, microphone, call-only and pause settings.

## Privacy

- Sound is kept in memory only, and nothing is written to disk until you save a clip.
- When a call ends, the sound in memory is cleared about 5 seconds later.
- clipvc doesn't connect to the internet.
- macOS shows its orange dot while the microphone is in use.

**Clips include other people's voices.** In many places you need everyone's permission to record a call, so tell the people you're talking to.

## Troubleshooting

- **Clips are silent:** check that clipvc is allowed to record system audio in **System Settings > Privacy & Security**.
- **Your voice is missing:** click the menu bar icon and look at **Microphone**. Automatic uses your Mac's default mic but skips Bluetooth ones, because using a headset's mic lowers its sound quality.
- **It says you're not in a call:** if you joined muted, unmute once. Detection waits for Discord to open your mic.
- **It keeps listening after you leave:** something in Discord, such as a video, is still playing sound.
- **There's an echo:** your mic is picking up your speakers. Use headphones.
- **Anything else:** if you used `install.sh`, look in `~/Library/Logs/clipvc.log`.

## Uninstall

```bash
./uninstall.sh
```

Your clips stay in `~/Music/clipvc`.

## How it works

It's written in Swift with no Xcode project; `build.sh` calls the compiler directly.

| File | What it does |
|---|---|
| `Sources/main.swift` | The app, menu, hotkey action and saving |
| `Sources/Capture.swift` | System audio through a Core Audio process tap, and the microphone |
| `Sources/Ring.swift` | The rolling 30 seconds, lined up by time so mic and system audio match |
| `Sources/CallWatch.swift` | Detects a Discord call from whether Discord is using audio |
| `Sources/Library.swift` | Loading, playing, cropping, renaming and deleting clips |
| `Sources/ClipWindow.swift` | The clip window |
| `Sources/HotKey.swift` | The system-wide hotkey |
| `Sources/MP3.swift` | MP3 encoding with LAME |

To open just the window on a folder of test clips, without recording:

```bash
CLIPVC_PREVIEW=/path/to/folder build/clipvc.app/Contents/MacOS/clipvc
```

## License

clipvc is open source under the [MIT license](LICENSE).

The built app includes [LAME](https://lame.sourceforge.io) and [mpg123](https://www.mpg123.de), which are under the LGPL. Their license texts are in [licenses](licenses). To use your own versions of them, change the paths in `build.sh` and rebuild.

clipvc isn't made by or connected to Discord.
