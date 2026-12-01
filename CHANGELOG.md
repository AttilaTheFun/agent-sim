# Changelog

## Unreleased

- arm64 Linux, natively (work in progress, docs/ARM64.md): `scripts/setup-arm64.sh` builds Darling with
  `patches/darling-arm64` (x86Sim's Darling changes merged with Darling's arm64 host support, and the fixes arm64
  needed) and x86Sim's Metal stand-in for arm64; `scripts/boot-arm64.sh` boots the iOS 27.2 runtime with no
  translator, through SpringBoard to the home screen, which backboardd draws whole, as it does apps (Settings).
  XCTest logic, app-hosted unit and UI tests run there (x86Sim's `xctest.py`), with XCTest's frameworks from an
  Xcode .xip (`XCODE_XIP`); `tests/apps/XCTestDemo` builds the test bundles on Linux with rules_applecross.
- `agent-sim xctest` runs a test bundle on the arm64 phone, and `bazel/` (the `agent_sim_rules` module) is a test
  runner for rules_apple's iOS test rules that calls it: `bazel test` of iOS unit and UI tests in a Linux container,
  on several phones (`agent-sim phones up N`), with `--expect` for bundles whose failures are deliberate.
- `agent-sim simctl` (and `xcrun simctl`, through an `xcrun` link): Xcode's simctl for the arm64 phones, the verbs
  CI scripts and Isomer's launcher use (list, create, boot, bootstatus, shutdown, delete, install, launch, terminate,
  spawn, io screenshot with `--mask`, ui appearance, keychain reset, status_bar). Visor's iOS proof runs on Linux
  through it, its pictures identical to a Mac's below the status bar but for the screen that shows a chat thread.
- `simctl status_bar override` holds the status bar as Apple's simulator does: the time (as Apple draws it, with the
  narrow space its "AM" left), cellular and Wi-Fi bars and modes, the operator and the battery's level and state.
- `simctl boot` then `bootstatus -b` boots a phone once, and `shutdown` returns once the phone is gone. Phones are
  found from the account's home directory, not `$HOME`, which `bazel test` changes.
- Phones boot x86Sim's slim job list by default (plus installcoordinationd and pasted): 35 of Apple's launchd jobs
  instead of 107, ~2.6 GB per phone running an app instead of ~3.2 GB, the same pictures and test results.
  `A64_JOB_LIST=std` boots the full list.
- SpringBoard's wallpaper posters and widget renderers are hidden (whiteouts in the runtime's overlay; the read-only
  runtime is untouched): SpringBoard starts them whatever the job list. An idle phone takes ~1.6 GB (37 processes),
  from ~2.0 GB. The home screen's wallpaper is black and its two widgets blank, as before. `AGENT_SIM_HIDE_POSTERS=0`
  keeps them. With posters hidden, `A64_JOB_LIST=std` leaves out PosterBoard's job, which launchd otherwise restarted
  for ever while SpringBoard waited on it at the Apple logo.
- A test chosen with `--only-testing` (or `bazel test --test_filter`) runs once, not twice: x86Sim's run list named
  each test in two forms (patches/x86sim-arm64, which setup-arm64.sh applies).
- `phones up` returns once the phone takes an app launch (Settings, launched and closed again) and has spent the first
  touch of the boot, which was dropped: ready 3-4 minutes after boot, with taps showing in about a second.
- A phone whose boot dies (launchd_sim killed: a SIGSEGV at the start of a boot, now and then) is booted again, up to
  twice, within seconds: `phones up` and `simctl bootstatus` waited 900 s on it before.
- `launchctl procinfo <pid>` (a `launchctl` link, as `xcrun`'s): whether iOS has suspended a phone's process
  (`jetsam state = suspended`), which Isomer's iOS launcher asks to bring a suspended app back to the front. Under
  Darling, RunningBoard now and then suspends the app in front about 30 s after its launch; the launcher couldn't see
  that on Linux and waited on it until its commands timed out (Visor's proof).
- `simctl launch com.apple.springboard` goes through FrontBoard, as Apple's does, instead of pressing home. On the home
  screen the press was taken for a gesture, and an app launched right after it (as Isomer's launcher does) was never
  put in front, so iOS suspended it about 10 s later: the cause of the suspensions above.
- Swift Testing (`@Test`) in hosted bundles runs on the phones, as XCTest does: XCTestDemo has such a bundle
  (XCTestDemoSwiftTesting). patches/x86sim-arm64/0002 names a parameterized test as itself in the results and JUnit,
  keeps Swift Testing's later lines out of a failure's message, and fails a run in which no test ran (exit status 2,
  as `agent-sim xctest` documents; an `--only-testing` that matched nothing passed before). `--only-testing` doesn't
  pick Swift Testing tests yet.
- A test bundle's Swift Testing tests all run: XCTest runs them after its own suite, and the runner stopped the app 20 s
  after that suite, cutting a longer run short without a word (isomer's hosted bundle: 7 to 10 of its 20 tests).
  patches/x86sim-arm64/0003 waits for Swift Testing's run to end, and a test it started but never ended fails.
- `simctl runtime list [-j]`: the runtime, Ready once Apple's files are there, for scripts that wait on it (Isomer's
  CI waited 120 s without it).
- `setup-arm64.sh` pins every download by version and SHA-256 (rustup-init and Rust, 7-Zip, ipsw, bazelisk), and
  builds on Ubuntu 26.04 too.
- `hooks/build.sh` builds the hooks on Linux too (Swift's clang, the MacOSX SDK from Xcode's .xip, LLVM's ld64.lld).
- Web pages no longer stay blank, and `open` brings Safari up after it was quit: reading the screen sent SIGUSR2 to
  processes still starting, which ended them; now only processes whose hook is ready are asked.
- `open` checks that Safari started for a web link and asks again once if it did not.
- `phone.sh` passes Darling's `DSERVER_*` log settings through to the phone.
- `status` reports a phone whose Darling server exited as crashed, and commands that read the screen say how to
  restart it, instead of timing out.
- The README opens with the dino-game clip.

- arm64: a signal no longer overwrites what Apple's code keeps below its stack pointer. Darwin lets a function use
  the 128 bytes there (the red zone); Linux puts a signal's frame on them when the handler runs on the interrupted
  stack, which Darling let every signal but the fault ones do. Every handler now starts on the alternate stack
  (patches/darling-arm64, xnu). A program hit by it saw data change under it at random.
- arm64: `getattrlist` answers a volume's attributes as XNU does. With the file system type's name, its subtype,
  the owner, the space used or the extended mount flags asked for, a volume's mount point, device and type name came
  back as garbage, or what followed the space used was read shifted (patches/darling-arm64, xnu). Found with
  Apple's own Time Machine code, which reads a volume's device name this way.
- arm64: apps launch again after one has been closed. SpringBoard's main thread could stop for good in a request
  for a workqueue thread (Darling made the request wait for a free thread; XNU queues it), holding a lock all its
  workers waited for; `launch` then got no reply. `agent-sim phones up` set it off by launching and closing Settings
  to see that a phone is ready (patches/darling-arm64, xnu).
- arm64: launches no longer stop being answered after a few apps: a request for a constrained workqueue thread is
  queued on a native arm64 host too, as x86Sim queues it for the processes it translates (patches/darling-arm64, xnu).
- arm64: Safari starts. JavaScriptCore reserves memory aligned to 4 GB with `vm_map` and a mask, which darlingserver
  ignored, and stops the program when the address is not aligned (patches/darling-arm64, darlingserver).
- arm64: a `WKWebView` in an app draws its page. WebKit's WebContent process reserves more address space than the
  machine has memory when it starts and stops when that fails; Linux's default overcommit heuristic refused the
  mapping, so the web view stayed empty (Isomer's Storybook WebView story). Anonymous memory is now mapped without
  commit accounting, as XNU maps it, whatever `vm.overcommit_memory` is (patches/darling-arm64, xnu).
- arm64: the phones use the job's proxy. `HTTPS_PROXY`, `HTTP_PROXY` and `NO_PROXY` in the environment of
  `agent-sim phones up` (or `scripts/boot-arm64.sh`) become the phone's Web and Secure Web proxies and their
  exceptions, so an app's `URLSession` and `WKWebView` requests go through the proxy; with none set, nothing changes
  (patches/x86sim-arm64/0004).
- arm64: a process no longer crashes now and then with a wild thread-data pointer. Darling's table of the threads'
  TSD bases lay right below the zero page it hands to a thread that has no base yet, and a write just below that
  page changed the base of a thread in one of the table's last slots; that thread then crashed, also in the signal
  handler (the test host of Isomer's hosted tests, about once in ten runs). A page of padding takes such writes
  (patches/darling-arm64, xnu).
- arm64: Maps starts. It makes some 500 dispatch workloops at once as it launches; the workqueue kept track of 64
  event batches in flight (requests have been queued, not held back, since the fix for SpringBoard's stuck thread
  request), and a batch it had lost track of was taken for another's when its thread returned, so two threads
  drained one workloop and libdispatch stopped the process. The workloops' table also had room for 256 only
  (patches/darling-arm64, xnu).
- arm64: a program can watch a file (kqueue's vnode events, dispatch sources on a file). Every such registration
  failed on arm64 (`EINVAL`): the watch was asked of Linux by x86-64's system call numbers, through a call whose
  arguments do not arrive on arm64, on an inotify descriptor `inotify_init()` never returned
  (patches/darling-arm64, libkqueue and xnu).

## 0.1.0

First release.

- `agent-sim` command line: `setup`, `up`, `down`, `status`, `snapshot` (the screen as accessibility elements
  with references), `tap`, `type`, `scroll`, `swipe`, `press`, `wait`, `screenshot`, `install` (.app, and .ipa
  device builds converted for the simulator), `uninstall`, `launch`, `terminate`, `apps`, `open`, `logs`, `pool`,
  `serve` (live H.264 view in a browser) and `mcp` (Model Context Protocol server).
- Setup for one command on Ubuntu 24.04: x86Sim, Apple's iOS 27.2 runtime, a pre-translated runtime, an iPhone 17
  Pro drawn at 2x, the system services apps expect, reduced effects and app accessibility.
- Fixes to x86Sim (patches/x86sim): web workers in Safari; apps with crash reporters no longer crawl.
- Hooks in the phone (hooks/): the accessibility reader, and permission prompts dismissed when their app quits.
- Several phones per VM with shared memory (KSM), and a pool of booted phones.
