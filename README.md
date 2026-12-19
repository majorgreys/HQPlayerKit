# HQPlayerKit

[![CI](https://github.com/majorgreys/HQPlayerKit/actions/workflows/ci.yml/badge.svg)](https://github.com/majorgreys/HQPlayerKit/actions/workflows/ci.yml)

A Swift client for the [HQPlayer](https://www.signalyst.com) control protocol
(XML over TCP port 4321): status and info, transport, volume, and the
filter / shaper / mode / sample-rate settings, plus saved profiles. Pure Swift
concurrency, no dependencies.

This is a personal project, written for fun and shared in case the Swift is
useful to someone else. It is what
[Centipede](https://github.com/majorgreys/centipede) uses to talk to HQPlayer.
It is 0.x, so the API can change between minor versions. Issues and pull
requests are welcome; I work on it in my spare time.

HQPlayerKit is an independent project, not affiliated with or endorsed by
Signalyst. "HQPlayer" is a trademark of Signalyst.

## Requirements

- macOS 14+
- Swift 5.10+
- HQPlayer 5 with control from the network allowed in its settings. I developed
  this against HQPlayer 5 Desktop on macOS. HQPlayer Embedded uses the same
  control protocol, but I have not run HQPlayerKit against it.

## Install

```swift
// Package.swift
.package(url: "https://github.com/majorgreys/HQPlayerKit.git", from: "0.1.0"),
// target dependencies
.product(name: "HQPlayerKit", package: "HQPlayerKit"),
```

## Usage

```swift
import HQPlayerKit

let hqp = HQPlayerClient(host: "192.0.2.20")       // port 4321 unless you pass one
try await hqp.connect()

let status = try await hqp.status()
print(status.activeFilter ?? "-", status.activeRate ?? 0)

let filters = try await hqp.getFilters()           // names and values for setFilter
try await hqp.setFilter(value: filters[0].value)
try await hqp.volume(db: -20)
await hqp.disconnect()
```

Also on `HQPlayerClient`: `getInfo`, `getShapers` / `getModes` / `getRates`
with the matching `setShaping` / `setMode` / `setRate`, `volumeUp` /
`volumeDown`, and `play`, `pause`, `stop`, `next`, `previous`, `seek(seconds:)`.
For commands without a wrapper, `send(_:)` takes a raw `HQPlayerCommand`.
Logging goes to `os.Logger` under `HQPlayerKitLog.subsystem` (default
`"HQPlayerKit"`).

## Things to know

- **Profiles are replayed settings.** I found no command that switches HQPlayer
  to a saved configuration, so an `HQPlayerProfile` is a named set of mode,
  rate, filter, shaper and volume, and `applyProfile(_:)` sends them one after
  another in that order. `HQPlayerConfig` reads and writes a host and a list of
  profiles as a JSON file at a path you choose.
- **One request at a time, no reconnecting.** The client is an actor with one
  TCP connection. After a connection failure every call throws until you call
  `connect()` again.
- **Discovery is a guess.** `HQPlayerDiscovery.discover()` broadcasts HQPlayer's
  discovery probe on UDP 4321 and returns whoever answers. I could not confirm
  the address HQPlayer listens on or the format of its reply, so treat an empty
  result as "unknown", not "none", and let the user enter a host.
- **The control port has no authentication.** Anything on the network that can
  reach port 4321 can drive HQPlayer. That is HQPlayer's design, not something
  this library adds or can fix.

## Sources

I did not find a published specification of the control protocol.
HQPlayerKit is a from-scratch Swift implementation and contains no code from the
projects below, but what it knows comes from them:

- [hqpwv](https://github.com/zeropointnine/hqpwv) by Lee Felarca, a web remote
  for HQPlayer: the command names and their attributes
  (`www/commands.js`).
- [hqp-control](https://github.com/jkp/hqp-control) by Jamie Kirkpatrick, a
  Python client for HQPlayer Embedded: a second implementation to check
  against. It switches profiles by replacing HQPlayer's config file and
  restarting it, which is how I concluded there is no command for that.
- Signalyst's own documentation: the HQPlayer 5 Desktop manual and
  [Configuring HQPlayer Embedded](https://signalyst.com/configuring-hqplayer-embedded/).

The rest came from sending commands to HQPlayer 5 Desktop (5.17) and reading
what came back.

## Used by

- [Centipede](https://github.com/majorgreys/centipede), a macOS menubar
  controller for Roon. Its `centipede hqplayer` commands and MCP tools are
  built on HQPlayerKit.

## Tests

```bash
swift test
```

## License

MIT. See [LICENSE](LICENSE).
