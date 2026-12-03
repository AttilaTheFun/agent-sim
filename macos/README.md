# macOS userland in a Linux container (work in progress)

**Moved (2026-12-03): this work lives in [AttilaTheFun/juicebox](https://github.com/AttilaTheFun/juicebox) now, with this
directory's history. What is here is where it stood at the move and is no longer kept up.**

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

## From this branch to a simulator's screenshot

Run from first to last on a fresh Nimbus container lease on 2026-12-01. Nothing of Apple's leaves the lease: the restore image comes from Apple's CDN, Xcode and
the simulator runtime from a Nimbus macOS VM.

**1. The lease.** A container of the `ios` image (`ghcr.io/attilathefun/agent-sim-arm64`, the pinned digest), 8
CPUs, 16 GB of memory and a disk of exactly 120 GB (Nimbus keeps a template for each image and disk size: until its
fix ships, no other size). The disk ends about 95 GB full. Run everything as root.

**2. Darling and the root** (about 12 minutes, most of it Apple's download):

```sh
git clone -b macos https://github.com/AttilaTheFun/agent-sim /root/as-macos && cd /root/as-macos
bash macos/rebuild.sh /root/macos2          # progress in ~/rebuild.log; the root is /root/macos2/root
rm -rf /root/macos2/fs /root/macos2/cache   # what the root was made from: 22 GB
python3 macos/make-user.py /root/macos2/root tester tester --admin --autologin
```

After a change to `macos/`, `bash macos/install.sh` rebuilds what changed (a minute); `build-applehost.sh` alone
is enough for `applehost.c`.

**3. Boot.** `bash macos/boot.sh /root/macos2/root /sbin/launchd <seconds>` boots Apple's launchd as process 1 and
ends the container when the seconds are up. One boot at a time. What you want run goes in
`<root>/private/var/db/agent-sim-run.sh` (run once, as root, by a LaunchDaemon; its output is `/tmp/agent-sim-run.out`
in the lease, and a path below `/Volumes/SystemRoot` in the container is the lease's own). The desktop is up some
40 s in; give a script a `sleep 15` first. Without launchd, `bash macos/run-init.sh <root> <script> [seconds]` runs
a script as the first process (its own prefix: `DPREFIX=/root/.macos-prefix-cli`; stdin is not a terminal, so give
programs that read it `< /dev/null`). The prefix (`~/.macos-prefix`) is the root's writable layer: delete it for a
clean system.

**4. Xcode's tools.** Copy Xcode into the root from a Nimbus macOS VM (`xcode_27_2`), as tar streams over a socket
(a VM reaches a container only through a forwarded port: lease the container with `ports: [9099]`, listen there,
and have the VM send to its gateway, `192.168.64.1`, at the port the lease prints):

```sh
# in the VM, from /
sudo COPYFILE_DISABLE=1 tar -cf - --exclude Library/Developer/CoreSimulator/Volumes \
  --exclude Library/Developer/CoreSimulator/Images --exclude Library/Developer/DeveloperDiskImages \
  Applications/Xcode.app Library/Developer | nc 192.168.64.1 <port>
sudo COPYFILE_DISABLE=1 tar -cf - Library/Apple | nc 192.168.64.1 <port>
```

Each stream is unpacked with `tar -x` (GNU tar says it ignores Apple's extended headers, thousands of times:
harmless), into the root once `rebuild.sh` has made it, or into a directory beside it that is then linked in
(`cp -al <stage>/. <root>/`; the few files the root already has stay the root's). Then, in the container: `xcodebuild -license accept`
(it writes `/Library/Preferences/com.apple.dt.Xcode.plist` into the prefix, so again after the prefix is deleted)
and, for runs without launchd, `mkdir -p /var/folders/zz/zyxvpxvq6csfxvn_n0000000000000/{C,T,0}`. With
`DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer`: actool, ibtool for AppKit, momc, clang, swiftc,
codesign and xcrun work under `run-init.sh`; ibtool for iOS needs step 5 and launchd.

**5. The simulator.** In the VM, `xcrun simctl list runtimes` mounts the runtime; copy it from the cryptex mount
(the mount below `CoreSimulator/Volumes` comes and goes), 17.5 GB, about 3 minutes:

```sh
# in the VM
cd /private/var/run/com.apple.security.cryptexd/mnt/com.apple.iPhoneOS.SimulatorRuntime-*/Library/Developer/CoreSimulator/Profiles/Runtimes
sudo COPYFILE_DISABLE=1 tar -cf - "iOS 27.2.simruntime" | nc 192.168.64.1 <port>
# in the lease: unpacked into <root>/Library/Developer/CoreSimulator/Profiles/Runtimes, then, once
python3 macos/bake-sim-cache.py "<root>/Library/Developer/CoreSimulator/Profiles/Runtimes/iOS 27.2.simruntime/Contents/Resources/RuntimeRoot/System/Library/Caches/com.apple.dyld/"dyld_sim_shared_cache_arm64*
```

(`bake-sim-cache.py` changes the cache's files, each once, and leaves the others as they are.) Then in the run
script, as the logged-in user:

```sh
export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
sleep 15; $DEVELOPER_DIR/usr/bin/xcodebuild -license accept
U="/bin/launchctl asuser 501 /usr/bin/sudo -u tester -H /usr/bin/env DEVELOPER_DIR=$DEVELOPER_DIR"
$U $DEVELOPER_DIR/usr/bin/simctl boot "iPhone 17"
sleep 170                                   # the home screen, on 8 cores without a GPU
$U $DEVELOPER_DIR/usr/bin/simctl launch booted com.apple.mobilesafari
sleep 25
$U $DEVELOPER_DIR/usr/bin/simctl io booted screenshot /Volumes/SystemRoot/tmp/safari.png
```

with a boot of 300 seconds or more, 400 for a device's first boot (it shows its progress bar for some minutes;
later boots reach the home screen in about three). `simctl boot` answers in about 20 s.

**Building** (2026-12-02). Bazel 9.3.1 (its Java server, its sandbox and process-wrapper) builds Visor's iPhone app
in the container with rules_applecross's toolchain and Xcode's SDKs, actool and ibtool: the same 24 files as a Mac's
build, 19 of them byte for byte, the executable but for the 31 bytes that differ between two Mac builds too. With
the GPU's commands run by Metal itself on the same Mac (`metalhost/`: `relay.py` in the container, `metalhost` on a
Mac, which dials it), the app icons actool renders and Assets.car (all 22 renditions) are the Mac's byte for byte,
and rules_applecross's `tools/xcode_equivalence.py` lists between a Mac's build and the container's what it lists
between two Mac builds: the signature and the executable. On mtlvk with no GPU (Mesa's lavapipe, no Mac anywhere)
the icons are the Mac's to within 2 levels of 255 in 99.8% of their pixels (3 at most; 85% of them equal), 16 of
Assets.car's 22 renditions are the Mac's byte for byte, and the tool says the same with `--approximate-icon-rasters`.
Compiles run side by side (a clean build of Visor, 677 actions on 8 cores, takes about four minutes); the machine ID
`boot.sh` makes is what lets clang lock the module cache. Names resolve (getaddrinfo, curl, git and Bazel's
downloader over HTTPS): `boot.sh` says the container's interface, router and name servers to configd, and applehost
answers NECP (the kernel's side of Network.framework's paths, which mDNSResponder asks its servers over) with one
path over that interface; IPv4 only, and none of the kernel's flows or policies. A build needs no desktop: without `--autologin` (no `/private/etc/kcpassword`) the system is some 180 processes and
3.5 GB instead of 390 and 7 GB, actool renders the same bytes, and the whole build, every dependency fetched by name
into empty caches, takes about eight minutes (run it with `sudo -u <user> -H`). Not there: bazelisk, which downloads
Bazel and then waits for ever on its socket (Go's network poller on this kqueue); put Bazel's own binary at
`/usr/local/bin/bazel`. codesign signs there as on a Mac, ad hoc and with an identity imported into a file
keychain (`security create-keychain`, `unlock-keychain`, `import`, `set-key-partition-list`): the same app and
certificate give the same CDHash on both, and an ad hoc signature the same bytes. Xcode alone is enough (no simulator
runtime).

**Metal itself as the GPU's host** (2026-12-02; `metalhost/`). mtlvk draws on Vulkan; for what a Mac draws, bit for
bit, iokitd's commands go to a Mac's Metal instead:

1. In the container, before the boot: `python3 -u macos/metalhost/relay.py /tmp/macos-mtlvk.sock <port>` (a port of
   the container that a Mac can reach: a Nimbus lease's forwarded one). It keeps the buffers' memory, which no Mac
   across a network can map, in step both ways. Start one afresh for each boot.
2. On a Mac (a Nimbus macOS VM): `swiftc -O -o metalhost macos/metalhost/main.swift`, then
   `metalhost --connect <container's address>:<port>` in a loop (it ends when a boot does; from a Nimbus VM the
   container's forwarded port is at 192.168.64.1).
3. Boot with `METAL_HOST_READY=1` (`boot.sh` then leaves the socket to the relay and starts no mtlvk). One program of
   the container is one "program number" at the host: a command buffer's ID >> 40.

For looking at what is drawn, all at the host and by its environment: `METALHOST_STORIES=1` (every command buffer in
short: its pass, pipelines by their functions' names, bindings, draws), `METALHOST_DUMP=<dir>` (the textures each one
drew, raw, level 0, rows packed: `<ordinal>-<texture>-<W>x<H>-f<format>.raw`; `METALHOST_DUMP_READS=1` for those it
read too), `METALHOST_HEX=<command buffer>` (bound buffers' bytes and what the shaders read, at each draw),
`METALHOST_CHECK=1` (a draw whose shaders read what is not bound), and `METALHOST_RECORD=<file>` with
`metalhost --replay <file>`: a run again in seconds without the container, `METALHOST_ONLY=<program>` for one
program's command buffers (always: the desktop's own passes over its wallpaper's two-plane surface hang the GPU, and
enough of them took a VM's GPU away until it was restarted), `METALHOST_LIMIT=<n>` to stop the `METALHOST_HEX`
command buffer after n draws; a replay ends at that command buffer and keeps its working attachments. `METALHOST_PATCH=<file>`
changes a bound buffer's bytes before a draw (lines of `<command buffer> <draw> <slot> <offset> <hex bytes>`), for
trying a recorded pipeline with inputs of one's choosing. A record holds
Apple's shaders: it stays in the lease it was made in.

**mtlvk on lavapipe against Metal, pass by pass** (2026-12-03). `metalhost/replay.py` plays one recorded run
(`RELAY_RECORD=<file>` on the relay) into either host and reads every pass back through the protocol; `compare` says
where two hosts' dumps differ. For Visor's icon (119 passes) no pass is equal and none is far off: the first passes
differ in 0.002 to 0.3% of their values by one unit in the last place of a half, a jump flood turns that into other
seeds winning ties, and the final composite differs by a few such units in 43% of its pixels (the "within 2 levels
of 255" of the finished icon). The first passes' difference is all on path edges of inexact slope, and its cause is
measured: an Apple GPU divides `float`s under fast math as `x` times its own reciprocal of `y`, and that reciprocal
is an approximation (of all 2^23 mantissas, one unit above the correctly rounded value in 859,417 and one below in
8,757; the same at every exponent and sign; no estimate-and-Newton form fits it). metal2vulkan emits one correctly
rounded division there. Measured the same way since (by the Apple Cross session, 2026-12-03): on `half`, exp2, exp,
rsqrt, sqrt, log2 and 1/x are correctly rounded (one or two inputs of 65,536 aside) and a/b is the half of the
`float` division; on `float`, exp(x) is exp2(x * 1.44269504f), exp2 is 2^floor(x) times a table of the fraction's
2^23 values (one unit above the rounded value in 36% of them, never below), sqrt(x) is x * rsqrt(x) rounded once,
and rsqrt is correctly rounded in 95.6% (one unit off otherwise). Matching the division takes that reciprocal as a
table measured on a Mac; nothing here does yet, and
the later passes' differences (blending and dither arithmetic on halves) are not looked at.

**Known faults** (2026-12-01). HEIF pictures decode (`sips` on a `.heic`, in a booted system: the decoder is an XPC service) but for a
band at the bottom of a large one. In the simulator: home-screen icons are the generic placeholder (the grid; the Mac's
own icon service draws real icons since command buffers submitted several at once are run),
the wallpaper is black, the Maps widget is empty (glass, blurs and the Calendar widget draw). No input (touches, keys),
no app install tried, no audio, tvOS and watchOS not tried. On the Mac side: see the state below (the default
wallpaper, Dock icons, shadows). FSEvents streams register and deliver nothing. `sudo` works; real passwords at a
login window do not (the user is logged in automatically).

State (2026-12-01, macOS 27.0.1 26A434, in one Nimbus container lease):

- A logged-in desktop (2026-12-01): with a user made by `make-user.py --autologin`, loginwindow, authd and
  SecurityAgent log the user in, launchd makes the user's domain, and Finder, the Dock, SystemUIServer,
  WindowManager, ControlCenter and some seventy agents start and stay up. WindowServer composes the frame through
  Apple's Metal plugin, iokitd and mtlvk: the menu bar (the Apple menu, Finder's menus, Spotlight), Finder's
  desktop icon with its label, the Dock's bar with the Trash, and the system's alert windows with their text and
  icons. Synthetic events work (`tools/click.js`, after `tools/grant-events.sh`): a posted click presses an
  alert's button. App Sandbox programs start (secinitd answers them; the wallpaper's and the widgets' extensions
  run).
- The wallpaper draws when it is a still picture (2026-12-01; the default, a video, stays black). Not there: the
  Dock's app icons, compute passes (blur, glass), window shadows (drawn as opaque black), some stray triangles,
  real input devices. Two alerts come up at login (an unreadable disk, a missing keychain). `boot.sh` ends the
  prefix's darlingserver when its time is up: start one boot at a time (a boot started while an earlier `boot.sh`
  still waits is ended by it; that was most of what looked like boots dying early).
- Xcode's command-line tools work (2026-12-01, Xcode 27.2 copied into the root from a Mac: `/Applications/Xcode.app`,
  `/Library/Developer`, `/Library/Apple`): actool (colours, images, app icons), ibtool (AppKit under `run-init.sh`;
  iOS under launchd with the simulator runtime), momc, clang, swiftc, the linker, codesign, lipo, xcrun and
  xcodebuild; programs built there run there. Against Xcode on a Mac, 215 of rules_applecross' 223 ibtool cases
  come out byte for byte the same (the other 8 need the tvOS and watchOS runtimes), and an asset catalog differs in
  one byte (the image encoder says "software"). Two set-up steps: `xcodebuild -license accept` (it writes into the
  prefix), and without launchd `mkdir -p /var/folders/zz/zyxvpxvq6csfxvn_n0000000000000/{C,T,0}`.
- Apple's iOS simulator boots and draws (2026-12-01): with "iOS 27.2.simruntime" copied to
  `/Library/Developer/CoreSimulator/Profiles/Runtimes` and its cache rewritten once (`bake-sim-cache.py`: the cache
  reads a thread register only a kernel can set), `simctl boot` brings a device to Booted, some 200 of its processes
  stay up (launchd_sim, backboardd, SpringBoard, widgets), and `simctl io booted screenshot` shows the home screen
  about three minutes later: status bar, widgets, icon labels, the Dock. Run it as the logged-in user, as on a Mac
  (`launchctl asuser 501 sudo -u <user> -H env DEVELOPER_DIR=... simctl ...`): as root, the device's shutdown takes
  the system with it. Not right yet: the wallpaper is black, app icons are placeholders, widgets are empty. Not tried:
  launching and installing apps, input.
- Compute passes run at the host (2026-12-01): a compute pipeline, its textures, samplers and buffers and its
  dispatches go to mtlvk as render passes do. Kernels with an imageblock (CoreAnimation's blurs, CoreImage's) need
  mtlvk to be told the imageblock's size: apply `macos/patches/mtlvk-imageblock-size.patch` in `~/x86sim` and build
  `linux/mtlvk` again (`cargo build --release`). With an mtlvk as it comes, set `IOKITD_NO_IMAGEBLOCK_KERNELS` for
  iokitd, or the first blur stops mtlvk.
- File watches work (kqueue's vnode events; no file was ever watched on arm64 before: see `install.sh` and
  `patch-kernel.py`), and FSEvents streams register (fseventsd starts; it delivers no events yet).
- `sample <process>` works on a hung program (addresses only; `ipsw dyld a2s` on the root's own cache names them),
  and a fault in the trace names the file and offset of code that is in no cache.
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
