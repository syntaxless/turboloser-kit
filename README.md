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
| `GPSFix.swift`, `NMEA.swift`, `RaceBox.swift` | Bluetooth GPS decoding: NMEA 0183 text (RMC + GGA) and the RaceBox Data Message (UBX framing, 80-byte payload, every message with its status, the fix only when valid). | iOS, macOS, Linux |
| `GoProProtocol.swift` | Open GoPro BLE: UUIDs, the commands both apps send (shutter, sleep, keep-alive, clock in local time with the zone, hardware info, status query), the packet assembler, status and hardware-info parsing. | iOS, macOS, Linux |
| `GoProCamera.swift` | One camera's decisions, from Dragon Drive: record, restart after a drop, pause, stop then sleep, Check, Test, pairing and timeouts, the card-full and too-hot notes. Tested without Bluetooth. | iOS, macOS, Linux |
| `BluetoothAccess.swift` | The locked-start rule for a Bluetooth device (`DeviceStart`: remembered, allowed, on), and `RememberedDevices`, the devices an app connects by identifier, one or many per role. | iOS, macOS, Linux |
| `RunHelpers.swift` | For Siri and the car screen: wait a few seconds for devices, and say a list ("OBD-II, your GPS and two GoPros"). | iOS, macOS, Linux |
| `BluetoothCentral.swift` | The app's one CBCentralManager with a restore identifier (iOS relaunches the app for a device mid-run and hands the connections back), created only when needed (no Bluetooth prompt for people with no device), connects by identifier with no scan, and routes each peripheral to its link. | iOS |
| `GPSLink.swift` | A RaceBox or NMEA GPS on the Nordic UART service, from Dragon Drive's RaceBoxLink: run and screen holds, reconnect at once on a drop, restored after a relaunch. | iOS |
| `GoProFleet.swift` | Several paired GoPros that start and stop with every run, locked too, from Dragon Drive's GoPros.swift: keep-alive and status every 3 s, reconnect and restart after a drop, pause from the car screen, sleep after, the stop inside a background task. | iOS |
| `DriveStats.swift` | Dragon Drive's drive stats (`analyze()` in its app.html) in Swift: distance, moving time, average and top speed, climb, g, and the timed runs (0-60, 60-130 MPH, 60 ft, 1/8 and 1/4 mile), with its `thin()` (full detail around hard accelerations) and point format. The logger shows them for a run and sends them with a run added to Dragon Drive. Both copies are tested against dragon-drive `contract/drive-stats.sample.json` (copied into `Tests/.../DriveSample.swift`). | iOS, macOS, Linux |
| `LiveActivityController.swift` | One Live Activity following the recorder: started with the run, updated only on a change and at most every 10 s, left alone once swiped away, strays from an earlier launch ended. | iOS 16.2 |

Each app keeps its own screens, Siri phrases and dialogs, CarPlay list, Live Activity layout and its own OBD-II code.
A device link and the app's own links share one `BluetoothCentral` (the app makes it with its restore identifier and
calls `setUp()` at once on a launch with `.bluetoothCentrals`).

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
