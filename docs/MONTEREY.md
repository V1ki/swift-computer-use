# macOS Monterey compatibility

The package and app target macOS 12.3 or later, the first release with
ScreenCaptureKit. The target Mac mini runs 12.7.6 on Intel x86_64.

## Implementation

- On macOS 12.3–13, display/window screenshots use the public CoreGraphics
  capture API. Screen Recording permission is still checked before capture.
  The first SCStream-based implementation timed out on the test Mac mini's
  Intel Iris GPU; the fallback avoids relying on those stream callbacks.
- On macOS 14+, capture continues to use persistent window streams and
  SCScreenshotManager. The legacy API is isolated behind an availability
  check because it is obsolete on macOS 15+.
- On older systems, the app's preview updates after each window screenshot;
  there is no persistent stream or system sharing-preview guarantee.
- On Monterey, text without an explicit AX element uses the existing
  clipboard-preserving paste implementation. TextEdit accepted physical-key
  shortcuts but discarded synthetic Unicode events in the device test.
  Clipboard changes made by another app during insertion are not overwritten.
  This fallback requires explicit activation. For background input, specify a
  writable AX element or use `set-value`; TextEdit ignored background paste
  and save shortcuts in testing, so they must not be treated as verified input.
- Explicit foreground control on macOS 12–13 uses AppKit’s legacy activation
  option; it is never enabled for background requests.
- Service deadlines and cleanup use APIs available on Monterey. Request
  elapsed time uses a monotonic DispatchTime clock.

## Build an Intel app on a modern Mac

Use a Swift 6 toolchain with an SDK supporting Intel. No Xcode or Swift
installation is required on the destination computer to run this bundle.

```bash
ARCH=x86_64 \
SCRATCH="$PWD/.build-monterey-intel" \
APP_OUTPUT="$PWD/build-monterey/SwiftCUA.app" \
./scripts/build-app.sh

file build-monterey/SwiftCUA.app/Contents/MacOS/CUAService
otool -l build-monterey/SwiftCUA.app/Contents/MacOS/CUAService
ditto -c -k --keepParent build-monterey/SwiftCUA.app SwiftCUA-monterey-intel.zip
```

The executable should report x86_64 and LC_BUILD_VERSION minos 12.3.
The script uses an existing Apple Development identity when available.
Keeping a stable signing identity avoids unnecessary privacy reauthorization.

## Deployment and permissions

Copy the app to the destination user's `~/Applications`. Install the provided
LaunchAgent template with `__APP__` and `__HOME__` replaced by that user's
absolute paths, then bootstrap it in that user's logged-in GUI domain.
Running the service from an SSH shell alone is not a replacement for a GUI
session. The target Mac must be logged in and unlocked for desktop use.

On Monterey, open System Preferences → Security & Privacy → Privacy, unlock
the padlock, and add/enable `SwiftCUA.app` under both Accessibility and Screen
Recording. This is a user-mediated macOS authorization; the installer does
not modify the privacy database or grant permissions itself.

Restart after granting access:

```bash
launchctl kickstart -k "gui/$(id -u)/dev.v1ki.swiftcua.service"
~/Applications/SwiftCUA.app/Contents/MacOS/cua doctor
```

The native CLI and its stdio MCP server do not require Node.js. The optional
JS client still requires Node.js 18+; it can instead run on the controlling
computer. SSH can run the native CLI/MCP server on the target computer.

## Validation scope

Validation must distinguish service startup, permission checks, and actual
desktop operations. `ping` and application enumeration do not establish
that screenshots or input work. Verify display and window screenshots, AX
readback, keyboard input, and a click using a disposable local document.
Compare the saved file and captured UI against expected text rather than
trusting a successful action response alone.


## Device validation (2026-11-14)

On a Macmini7,1 with Intel i7, Intel Iris, 16 GB RAM, macOS 12.7.6 and a
1920×1080 display, the signed x86_64 release app passed:

- LaunchAgent startup, socket handshake and both privacy checks.
- Running-app enumeration and native MCP initialization/tool discovery.
- AX tree reads and coordinate clicks in a disposable TextEdit document.
- Foreground select-all, English/Chinese insertion and save shortcuts;
  saved bytes and AX text were checked against the complete expected value.
- Window and full-display screenshots, inspected for actual rendered content.
- Background AX text changes with foreground app and cursor preserved;
  saving the result used explicit activation.

The test does not establish compatibility with every application, a locked
screen, or all older GPU/OS combinations. macOS 12.3–13 is a build/runtime
compatibility range; 12.7.6 is the old-system version actually tested here.
