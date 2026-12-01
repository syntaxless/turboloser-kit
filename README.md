# TurboloserKit

The iPhone recording code shared by [Dragon Drive](https://github.com/syntaxless/dragon-drive) and
[Dyno Logger](https://github.com/syntaxless/virtual-dyno-logger), so both apps behave the same way when they record.
It is a Swift package; each app adds it by URL and keeps its own screens, Siri phrases, CarPlay list and Live Activity.

## What's in it

| File | What it does | Builds on |
| --- | --- | --- |
| `RunJournal.swift` | Crash-safe file of the run being recorded: every reading is appended as it arrives, so a run survives the app being closed, ended by iOS or crashing, and the next launch saves it (`pending()`) or carries on with it (`resume()`). Readable with the phone locked. | iOS, macOS, Linux |
| `LocationAccess.swift` | The location permission and the one rule for starting a run's GPS: on screen with any permission, locked only with Always, never with location off; a Bluetooth GPS needs no permission. | iOS, macOS, Linux |
| `RunLocation.swift` | The iPhone's GPS set up for a run: best accuracy for driving, never paused, background updates with the blue pill, and a `CLBackgroundActivitySession` for the length of the run on iOS 17+. Also the Always prompt that answers even when iOS no longer shows it. | iOS |

Next (not here yet): one Bluetooth central with state restoration and remembered-device reconnect, RaceBox, GoPro
(several cameras, restart on drop), NMEA, and the Siri and Live Activity helpers.

## Using it

```yaml
# XcodeGen (Dyno Logger)
packages:
  TurboloserKit:
    url: https://github.com/syntaxless/turboloser-kit
    branch: main
```

In Xcode: File > Add Package Dependencies, paste the URL. Pin to a tag once there is one.

## Tests

`swift test` runs the Foundation parts on any Mac or on Linux (`swift:6.0` in CI). The iOS part is compiled by CI
on macOS for the simulator.
