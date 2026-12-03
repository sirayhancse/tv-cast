# TV Cast

Cast videos from this Mac to a Chromecast / Google TV (e.g. Xiaomi Mi TV) with English subtitles.

- **TV Cast.app**: a native SwiftUI media-player app (window + menu bar mini player).
- **tvcast**: the command-line tool the app uses (also handy on its own: `tvcast help`).

## How it works

The Mac serves the video file over Wi-Fi with [catt](https://github.com/skorokithakis/catt) and tells the TV to play it.
Embedded text subtitles (English preferred) are extracted with ffmpeg and sent along.
The TV is found automatically on the network (`catt scan`); you can also enter its IP address in the app.

The Mac must stay awake and on the same Wi-Fi while casting. The app's
"Keep playing when locked or lid closed" switch runs `pmset -a disablesleep 1` (asks for your password).
Turn it off afterwards to save battery.

## Requirements

```
brew install ffmpeg pipx
pipx install catt
```

## Build / install

```
./build.sh          # builds the icon + app and puts "TV Cast.app" on the Desktop
ln -sf "$PWD/tvcast" ~/.local/bin/tvcast
```

## Files

| File | What |
|---|---|
| `TVCast.swift` | the app |
| `make-icon.swift` | draws the app icon |
| `build.sh` | compiles and packages the app |
| `tvcast` | command-line caster used by the app |

Built with Command Line Tools only (no Xcode). The CLT lack SwiftUI's `@State` macro plugin,
so the app uses a small `Local<T>` ObservableObject with `@StateObject` instead.
