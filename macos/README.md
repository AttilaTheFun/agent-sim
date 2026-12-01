# macOS userland in a Linux container (work in progress)

Apple's own macOS programs (arm64e, from Apple's restore image), with Apple's dyld and Apple's dyld shared cache,
running on arm64 Linux: Darling serves them as their kernel. Nothing of Apple's is in this repository; the root is
made on the machine from Apple's download (`make-root.sh`).

How a process is put together (`applehost.c` has the long version):

- **The kernel side** is an ordinary Darling program, `applehost`, which mldr starts in place of any arm64e program
  in a root that has a baked cache. With it come Darling's dyld, Darling's libSystem and Darling's XNU emulation, all
  above 2^46 in the address space.
- **The Apple side** is the program, Apple's dyld and the dyld cache, unmodified, where a Mac has them. Its system
  calls (`svc #0x80`) are delivered by a seccomp filter as SIGSYS to applehost, which runs them in the emulation and
  answers as XNU does.
- **The cache is baked once** (`dscbake`, 4 s): its pointers fixed up ahead of time, its reads of the thread
  register redirected, so every process maps the same files.

| File | What |
|---|---|
| `dscbake.c` | the dyld cache as files a Linux process maps as they are |
| `applehost.c`, `build-applehost.sh` | the kernel side of an Apple process |
| `patch-kernel.py`, `install.sh` | the changes to Darling (mldr, dyld, darlingserver, the emulation) on top of `scripts/setup-arm64.sh`'s checkout, and their build |
| `make-root.sh` | Apple's system volume and cache into a root directory |
| `make-user.py` | a local user written into such a root (`make-user.py <root> tester tester --admin --autologin`), logged in at boot where asked |
| `run-init.sh`, `boot.sh` | a container on that root: a script, or Apple's launchd, as its first process |

State (2026-12-01, macOS 27.0.1 26A434, in one Nimbus container lease):

- A logged-in desktop (2026-12-01): with a user made by `make-user.py --autologin`, loginwindow, authd and
  SecurityAgent log the user in, launchd makes the user's domain, and Finder, the Dock, SystemUIServer,
  WindowManager, ControlCenter and some seventy agents start and stay up. WindowServer composes the frame through
  Apple's Metal plugin, iokitd and mtlvk: the menu bar (the Apple menu, Finder's menus, Spotlight), Finder's
  desktop icon with its label, the Dock's bar with the Trash, and the system's alert windows with their text and
  icons. Synthetic events work (`tools/click.js`, after `tools/grant-events.sh`): a posted click presses an
  alert's button. App Sandbox programs start (secinitd answers them; the wallpaper's and the widgets' extensions
  run).
- Not there: the wallpaper (WallpaperAgent gets one from its image extension, which decodes the picture; what
  the extension then draws of it by GPU is black: textures the GPU stand-in does not make), the Dock's app icons, compute
  passes (blur, glass), window shadows (drawn as opaque black), some stray triangles, real input devices. Two
  alerts come up at login (an unreadable disk, a missing keychain). About one boot in four ends some 20 s in
  (every process aborts at once; a zero-byte `core` appears in the prefix: darlingserver, probably).
- The root goes without syspolicyd and biometrickitd (see `make-root.sh` for why).

- The clock is Apple silicon's (2026-12-01): mach time in 24 MHz ticks, timebase 125/3, wherever it crosses to
  Apple's programs. Swift's runtime and others convert with that factor without asking; with nanoseconds every
  Swift sleep and timeout ended at once. `tools/clocks.js`, `timers.js`, `dtime.js` and `dafter.js` check clocks,
  waits and libdispatch's timers from inside the system (`osascript -l JavaScript`, which also runs without launchd).
- Programs built for plain arm64 run as well as Apple's arm64e ones (a Swift program built by Xcode does), on the
  same cache with the same dyld, as on a Mac.
- Command-line programs run: Apple's bash, zsh, perl, awk, ls, ps, sysctl, plutil, sqlite3, curl, ssh, sw_vers and
  the like, with threads, pipes, fork, exec and posix_spawn. Fifty launches of `/usr/bin/true` take 0.52 s; an idle
  process is 14 MB (PSS), 1.7 MB of it private.
- Apple's launchd runs as process 1 and starts the system's daemons: about 350 programs in a 70 s boot, some 78
  processes running. They answer each other: from a script that launchd starts, `launchctl print system` and
  `launchctl list` (405 services), `ps`, `id` (opendirectoryd), `defaults read` (cfprefsd), `dscl . -list /Users`
  and `log show` (logd's unified log) all work. configd, notifyd, securityd, loginwindow and the like stay up. Two
  faults are left per boot: an assertion in analyticsd and a trap in Spotlight's metadata server.
- Darling's own programs run beside Apple's (started with `DYLD_ROOT_PATH` naming Darling's tree; mldr loads them
  above 2^46). Darling's `iokitd` runs this way as a LaunchDaemon and is the host's IOKit; `macos/iokitd` adds the
  services Apple's programs look for first (IOHIDSystem with its shared event memory, and stand-ins by name for the
  TimeSync driver). With `IOKITD_TRACE` it says what it is asked: `/tmp/iokitd.err` is the list of what is missing.
- WindowServer starts, opens IOHIDSystem, gets its time-sync manager from clocksyncd, makes its session and finds
  the display: `macos/iokitd` publishes a virtual Mac's (`AppleParavirtDisplay`, an IOMobileFramebuffer, 1920 by
  1200) with IOSurfaceRoot beside it. WindowServer looks up the display's surface, which applehost maps into it,
  and submits a first swap; iokitd writes each submitted frame to `/tmp/iomfb-frame-<n>.ppm` (black so far). It
  registers its hot-plug, power and vsync callbacks (notification ports; none is called yet).
- WindowServer runs with Apple's own Metal plugin for a virtual Mac's GPU (`AppleParavirtGPUMetalIOGPUFamily`,
  unmodified), and what it draws is drawn: `macos/iokitd` answers the GPU's kernel interface as a virtual Mac's
  kernel does (device, queues, resources, shared memory, submits; learnt with `macos/metal-probe` on a real one),
  reads the plugin's command stream and hands it to **mtlvk**, x86Sim's Metal on Vulkan (Mesa's lavapipe without a
  GPU; `boot.sh` starts one), which the iOS phones draw with too (`macos/iokitd/MetalHost.h`): shader functions
  as the metallibs they arrive as, render pipelines from Metal's own packed descriptions, samplers, depth and
  stencil states, textures over the program's memory, over IOSurfaces, or the host's own, and the dozen commands
  WindowServer uses (render pass, pipeline, buffers, textures, samplers, viewport, scissor, draws). The probe's
  triangle reads back right, and WindowServer's first frame is its startup gray, then black. applehost maps what a
  kernel would map into the caller and carries the connection's traps.
- WindowServer finishes starting and serves; the display says it is plugged in and WindowServer sets it up
  (gamma, a swap). loginwindow makes its session and runs its event loop (with `/private/var/db/.AppleSetupDone`
  in the root; without it, it starts Language Chooser, which waits for Bluetooth), but shows nothing yet: it is a
  first boot with no user, and it waits on the installer's and Setup Assistant's services. No vsync is sent yet,
  and each submitted frame's surface is not yet what the display shows (`MTLVK_DUMP_PASSES` writes every pass).
  macOS 27's WindowServer has no software compositor: without an accelerator (`IOKITD_NO_ACCELERATOR`) it waits
  30 s and aborts.
- Programs are who their signatures say: entitlements, signing identifier, team, state and code hash come from the
  code signature in the program's file (`csops`), every program is in the trust cache and meets launch constraints
  (AMFI), and audit sessions exist (a session per login, in each message's sender token). Servers that vet their
  callers (WindowServer, launchservicesd, containermanagerd and with it airportd, apsd, cloudd) work for it.
- The system stays up: a minute in, about 100 processes run and launchd has restarted nothing critical. (Before,
  launchd began a reboot some 25 s in, "critical process crashes: runningboardd": the root has to look like an
  APFS volume on a disk that IOKit and DiskArbitration know, with Preboot a volume of its own.)
- Still failing each boot: Spotlight's `mds` (a fault), `analyticsd` (an assertion), a few daemons that restart
  (KernelEventAgent, xprotectd, containermanagerd_system, lsd), and some that stop on a trap again and again
  (geod, mobileactivationd, callservicesd, ThumbnailsAgent, identityservicesd, CommCenter). `log show` works from
  a script inside the system (private data is redacted); it is the best view of what a program thinks is wrong.

Seeing what happens: `APPLEHOST_VERBOSE=1` in a process's environment traces it and what it starts (system calls with
paths, what is written, kevents, sysctl names, faults with a backtrace, abort reasons). A file
`<root>/private/var/db/applehost-verbose` asks for a short trace of every process (launchd's children get a clean
environment) in `/tmp/applehost-trace.log`. Three more files there are for hunting one thing down: `applehost-probe`
(addresses of the program whose registers to show when reached), `applehost-watch` (a string to follow in memory)
and `applehost-find` (a string to look for when a program aborts). `ipsw dyld a2s <cache> <address>` names an address of the cache.
A first line in `applehost-verbose` (part of a command line, such as `libexec/opendirectoryd`) gives the processes
it matches the full trace in that file; every line names its process. `applehost-backtrace` holds a call's number
(a Mach trap's negative, and how many times) whose callers to show, or `dump <seconds>` for where every waiting thread is by then.
Results of Mach traps are in hexadecimal. launchd's own log is in the prefix,
`private/var/log/com.apple.xpc.launchd/launchd.log` (why it restarts or shuts down); `diskarbitrationd -d` writes
`private/var/log/diskarbitrationd.log`; `/tmp/iokitd.err` is what IOKit was asked and did not have.

Known gaps: a thread
Apple's libpthread made runs its system calls on its own stack; launchd's log socket fills up (its reader is not
woken); `xcrun`-style tools need Xcode in the root; the mount phases of boot are a stand-in (`make-root.sh`).
