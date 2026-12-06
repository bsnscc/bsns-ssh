# Native mosh concurrency check

Run `sh Tests/NativeMosh/run.sh` from the repository root after populating the
vendored mosh sources. Requires a C++17 compiler and zlib.

Eight threads use the same compressor for 2,400 round trips with distinct
payloads. This exercises simultaneous mosh sessions, whose queues previously
shared an unprotected scratch buffer. Corruption could reach the fatal
protobuf parse assertion in `FragmentAssembly::get_assembly()`.

On 2026-10-28 the original implementation failed 2,364 round trips; the patched
implementation failed zero. Build 113 device crash reports symbolicated to
this receive/assembly path. This check verifies the buffer fix; foreground,
roaming, and concurrent-session acceptance still require a physical device.
