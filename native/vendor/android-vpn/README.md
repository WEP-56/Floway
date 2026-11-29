# Android VPN patches A001 / A002

`vp-tun` is copied from vp_core 1.7.10, commit
`c88e1a5754a6aa1884e608426f5d80652ecc0649`. Its manifest declares MIT;
upstream at that revision has no standalone license notice. Preserve this
provenance. The previous 1.1.0 vendor directory remains inactive.

Only Android behavior changes. A001:

- Borrow the host's FD and duplicate it immediately before tun::Device adopts
  it. The host retains its descriptor throughout startup/failure/rollback.
  tun 0.8.14's Android Device owns and closes the duplicate on every exit.
- TUN TCP port 53 uses the same build_dns_reply and fake-IP pool as UDP.
- A failed IP stack exits its task so the host/service can detect a dead VPN.

A002 adds `reset_android_sessions` for live manual selector changes. Upstream
`ConnTable::close_all` does not own TUN UDP tasks, TCP still dialing, or the
single-task TCP relay. Every non-DNS TUN task subscribes to a reset generation
before spawning; a reset drops its dispatch future and clears its connection
entry. TCP relay guards abort any child pumps. The TUN device, IP stack, DNS
tasks and fake-IP pool remain alive. UDP can establish a new session from the
same external socket; TCP callers reconnect. This is not seamless migration.

The adjacent `ipstack` copy is the vp_core dependency ipstack 1.0.1 from
crates.io (checksum `e889a45c1ce3e97268ad2249951528563ec1d02a120fecbd4db690beac34f7fd`,
upstream VCS `a343ea8c696e761acce8dbcd6687c862ecd8aacd`). Its Apache-2.0 LICENSE
and source notices are included. Only Android uses this copy; other platforms
retain the registry dependency. A002 changes `src/stream/tcp.rs` in two places:
dropping a live session sends RST before discarding its state, and stray ACKs
after removal receive a reset using their ACK sequence. Without these changes,
cancelling the relay stopped traffic but applications timed out waiting for the
old TCP connection. README heading style and blank documentation comment
whitespace are normalized for Git checks. No Cargo registry/cache source is edited.

All remaining vp_core dependencies stay pinned to the same upstream commit. Cargo
workspace dependencies are expanded in the copied manifest. No core checkout
in the user's Cargo cache is edited.

Socket protection is in the host's android_vpn.rs, not a core source patch.
Android linking wraps socket and getaddrinfo within libflvp_host.so: every
Internet socket (including DNS, DoH and QUIC dependencies) calls VpnService
protect before use. libc resolution uses android_getaddrinfofornetwork on
the physical network selected before VPN establishment. Wrapping does not
affect Flutter/JVM or other applications, and no app UID is excluded.

Device validation: Android 15 x86_64, external-UID TCP via SOCKS5, UDP
ASSOCIATE round trip, UDP/TCP/system DNS fake-IP consistency, notification
stop and system settings revocation. TUN FDs are 3 while connected and 0
after stop; five cancellation/reconnect rounds finish without FD growth.
See tools/probe_android_vpn.py and integration_test/android_vpn_test.dart.
The switching regression is integration_test/android_switch_test.dart, using
three marked SOCKS endpoints and the same independent-UID probe application.
It checks existing UDP/TCP sessions as well as new TCP/UDP requests, selector
generation, source rollback, cached fake-IP and stop during resource loading.
Arm64 is build-validated only. Network recovery is implemented in the host and
Android service, reusing the session reset above. Emulator Wi-Fi loss/recovery
is covered by integration_test/android_network_test.dart; real Wi-Fi/cellular
handover remains unverified. See docs/android-development.md for the scope.
