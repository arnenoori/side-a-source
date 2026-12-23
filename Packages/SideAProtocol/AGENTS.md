# SideAProtocol

The wire between the Mac (and the Linux daemon), the phone and the relay. `docs/remote/protocol.md` is the spec: change it in the same commit as the code.

- Targets: `SideAProtocol` (types, pairing, push, confirm, tunnel frames), `SideAProtocolFixtures` (frozen JSON), `SideARemoteKit` (phone client on Network.framework) and `SideASessionKit` (SwiftUI session views). The last two are Apple only and absent from Linux builds by the manifest.
- **Must build and pass on Linux**: `SideAProtocol` and `SideAProtocolFixtures`. Keep Network.framework out of them (it belongs in `TunnelMux.swift` and `SideARemoteKit`), and run `scripts/linux-check.sh` after touching either.
- Changes are additive and optional: a new field is optional and omitted when empty (never `null`), a new behaviour is gated by a capability the Mac advertises, and an old phone and an old Mac must keep working. Never rename or remove a field.
- Cover a new case in `Fixtures/v1/future` where forward compatibility matters (`fixturesAreFrozen` guards the rest).
- Strings the relay also uses (push categories, loc-keys, tunnel control words in `Push.swift` and `Tunnel.swift`) are mirrored in `relay/src`: change both sides and their tests together.
- Tests: `swift test --package-path Packages/SideAProtocol`. `apps/ios` builds against this package, so `scripts/check.sh` also runs the iOS tests for any change here. Network tests bind port 0.
