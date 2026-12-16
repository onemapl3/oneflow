# Where this code comes from

Poki, https://github.com/JosssphZhou/poki, at commit `aad24605` ("fix(release): require owner approval before
publishing (#175)"), the last commit with Native services (added in `91fbb486`, taken out again in `e5071ac5`).
License: AGPL-3.0-only, see `LICENSE` (Poki's own, copied unchanged). Copyright Poki's authors.

OneFlow uses Poki's device automation: an iPhone or iPad drives itself with Poki's PokiCore
`look` / `do` over Poki's native services, through a loopback VPN, after pairing with itself the way Poki does.

## Vendored sources

| Here | Poki (at aad24605) |
| --- | --- |
| `PokiCore/Sources/PokiCore/` | `native/ios/PokiCore/Sources/PokiCore/` |
| `PokiCore/Package.swift` | `native/ios/PokiCore/Package.swift` (changed, see below) |
| `PokiLoopback/Sources/PokiLoopback/` | `native/ios/PokiLoopback/Sources/PokiLoopback/` |
| `PokiLoopback/Package.swift` | `native/ios/PokiLoopback/Package.swift` (changed, see below) |
| `App/NativeServicesWDA.swift`, `App/PokiKeyboardTyping.swift`, `App/NativeIME.swift` | `native/ios-app/Poki/Runtime/` |
| `App/KeyboardShared/KeyboardLink.swift`, `App/KeyboardShared/KeyboardTyper.swift` | `native/ios-app/KeyboardShared/Sources/KeyboardShared/` (the Poki app compiles these directly too) |
| `include/poki_launcher.h` | `native/launcher/include/poki_launcher.h` (with the port setter below) |
| `LICENSE` | `LICENSE` |

## Changed

- Fixed-step Moments and 小红书 runs disable pictures in PokiCore screen reads. A missed tap resets only the native input worker, using PokiCore’s deadline helper.
- `App/NativeServicesWDA.swift` (12-10): a tree read, cached or on its way, is never answered for a read asked after a
  touch or a key sent after it began (the tap's own read was the tree from before it); `GET /wda/locked` is answered by
  a tree read in the last 2 s that was not locked. Also the single picture lane and `freshScreenshot` (12-09).
- `PokiCore/Package.swift`: the test target `PokiCoreTests` and the executable target `poki-sim-check` are left out,
  and their folders (`Tests/`, `Sources/poki-sim-check/`) are not copied. A comment says so in the file.
- `PokiLoopback/Package.swift`: the test target `PokiLoopbackTests` is left out, and `Tests/` is not copied.

- OneFlow adds the remote-pairing port setter to the launcher header. All native clients in the app connect to this device.

## Copied or adapted into OneFlow's own folders

| Here | Poki (at aad24605) |
| --- | --- |
| `PubFlow/Agent/PokiAgentSystem.txt` | `native/ios-app/Poki/Chat/Harness/agent-system.md` (unchanged) |
| `report_plan` / `finish_task` tool descriptions in `PubFlow/Device/Publisher/PhoneAgent.swift` | `native/ios-app/Poki/Chat/Harness/Harness.swift` (adapted: finish_task is checked by OneFlow reading the screen) |
| `PubFlow/Device/DiskImage.swift` | `native/ios-app/Poki/Runtime/DiskImageStore.swift` and `RustLauncher.swift` (adapted: download kept in OneFlow's container, a launcher run with `in_process` that mounts the image and is stopped again) |

PhoneAgent gives the model PokiCore's own `look` and `do` tools (`PokiCore.toolCatalogJSON`, `toolInstructions`). Its
`SensitivityRules` for that loop take 小红书 and 微信 out of the messaging apps (PokiCore matched 「发布」 inside the album
name 「OneFlow 发布」 and stopped every typed return); PhoneAgent refuses the Post, delete and draft buttons itself.

## Built from Poki, not copied

PokiLauncher (Rust static library `liboneflow_poki_launcher.a`, Poki's `native/launcher`) is built by
`native/launcher/fetch-idevice.sh` (Poki's patched idevice) and cargo. The build applies `remote-pairing-port.patch` and `launch-payload-url.patch` (a launch that carries a link for the app to
open, CoreDevice's `payloadURL`; `App/NativeServicesWDA.swift` passes a `url` given to `/wda/apps/launch` and `/wda/apps/activate`)
and `screenshot-preview.patch` (on-demand CoreDevice JPEG capture for photo identity checks, with DVT capture on devices that decline JPEG) to a temporary copy:
`apps/ios/scripts/poki-launcher.sh` (Poki in `${POKI_DIR:-~/Projects/.deps/poki-native}`, cloned when missing, at
`aad24605`), for `aarch64-apple-ios` and `aarch64-apple-ios-sim`. project.yml links it from there.

## OneFlow's own code written after Poki's

- `apps/ios/PubFlowTunnel/PacketTunnelProvider.swift`: after Poki's `native/ios-app/PokiTunnel/PacketTunnelProvider.swift`
  (same PokiLoopback settings and packet reflection; the stop signal's suffix is inlined from Poki's
  `native/ios-app/Shared/TunnelStopSignal.swift`).
- `apps/ios/PubFlow/Device/`: `Loopback.swift` (after Poki's `Poki/Loopback/LoopbackTunnel.swift`), `DevicePairing.swift`
  (after Poki's `RustPairing` in `Poki/Runtime/RustLauncher.swift`), `KeepAlive.swift` (after Poki's
  `Poki/Runtime/KeepAlive.swift`), `PokiDriver.swift` (its host after Poki's `AppCoreHost` in `Poki/Runtime/LiveCore.swift`),
  and `AppFiles.swift`, which gives NativeServicesWDA the pairing file it reads (`AppFiles.pairingFile`, as Poki's
  `Poki/App/SetupState.swift` does).
