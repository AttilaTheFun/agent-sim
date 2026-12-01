# Darling for the iOS simulator on arm64 Linux

Patches that turn darlinghq/darling `master` (the commits in `BASE.txt`; arm64 host support is darling#1818) into a
Darling that runs Apple's arm64 iOS simulator runtime natively on arm64 Linux (docs/ARM64.md).
`scripts/setup-arm64.sh` checks out those commits and applies them. They change Darling's code and carry x86Sim's,
so they are under those projects' licenses (Darling's GPL-3.0 and its components' own; x86Sim's forks are
GPL-3.0-or-later), not agent-sim's Apache-2.0.

Each `<name>.patch` is the whole difference from the commit master pins for that submodule (`darling.patch`: the
top-level repository) to the tree that was built and booted. Most of it is x86Sim's work: the `x86sim` branches of
its Darling forks (the commits in `BASE.txt`), merged into master's commits. The rest is the merge and the arm64 port.

## x86Sim's Darling changes, merged

x86Sim's forks are 5-129 commits ahead of upstream (xnu 129, darlingserver 73, libkqueue 16, iokitd 9, libplatform
6, libpthread 5, dyld 5, libunwind 4, sqlite 4; docs/REPOS.md in x86Sim lists them): workloops and the cooperative
thread pool, Mach memory entries and VM maps, exceptions and host ports, file flags, PF_ROUTE, csops, IOSurface
memfds, and the iOS-simulator exports. Twelve files conflicted:

- **xnu:** where x86Sim and this port fixed the same thing (Darling's `_libkernel_functions` additions are only
  valid in its own version 4 structure; `F_ADDFILESIGS_FOR_DYLD_SIM`), x86Sim's version, plus the guard it lacked on
  master's arm64 TSD lookup. `sigexc.c` and `mach_traps.c`: both sides.
- **darlingserver:** master's thread-suspension design (`suspension_gate`) over x86Sim's (`block_suspend_gate`):
  both fix the same race and master's is newer; x86Sim's removal of dead threads from their task's list kept.
  `processSignal` keeps master's exception state.
- **libkqueue:** both new filters (master's EVFILT_MEMORYSTATUS, x86Sim's EVFILT_SOCK); x86Sim's per-knote
  EV_UDATA_SPECIFIC.
- cocotron, metal and swift (macOS-side, unused by the simulator) stay at master's commits.

## The arm64 port

| Where | What and why |
|---|---|
| darlingserver `process.cpp` | Every process died at once on kernels without `CONFIG_CROSS_MEMORY_ATTACH` (Apple's containerization kernel): `process_vm_readv`/`writev` answer `ENOSYS`. Falls back to `/proc/<pid>/mem`. |
| darlingserver `memory.c` | Client memory was rounded to duct-tape's 16K arm64 `PAGE_SIZE` (its VMAPPLE configuration) while Linux maps it in 4K pages: a range began up to 12K below its mapping. `mach_make_memory_entry` of libdispatch's firehose buffer failed (`KERN_INVALID_ADDRESS`, every process aborted at its first `os_log`) and syscall 599 handed mtlvk the wrong pages. Rounds to the host's page size (the same as before on x86-64). Also master's `#ifndef copyinmsg` guards, lost in the merge. |
| darlingserver `memory.c` (`mach_vm_region`) | Answered `KERN_INVALID_ADDRESS` for any region at or above x86-64's user limit (meant to hide `[vsyscall]`). arm64 Linux's user space reaches 2^48 and it maps hint-less memory near the top, out-of-line memory received in Mach messages among it, so backboardd's render server, which checks every buffer a client sends that way, refused them all: only IOSurface content (the wallpaper) was drawn. The limit is 2^48 on arm64. |
| darlingserver `fastcontext.cpp`, `thread.cpp`, `task.c` | x86Sim's x86-64-only context switch and debug-state flavors: built on x86-64 only (glibc's `getcontext`/`setcontext`, no task debug state elsewhere). |
| xnu emulation | x86Sim's syscalls that arm64 Linux lacks (`open`, `stat`, `readlink`, `poll`): their `*at`/`ppoll` forms (on both architectures). `struct stat64` -> `darling_stat64_t`. `__NR_openat2` defined. The workqueue's stack switch and stack-pointer read in arm64 assembly. `__builtin_ia32_pause` -> `yield`. `access(NULL)` answers `EFAULT` (os_variant asks it). |
| dyld (Darling's) | The SyscallHelpers table for `dyld_sim` at version 18. `dyld_sim`'s `TPIDRRO_EL0` reads become the TSD trap libsystem_kernel emulates. The simulator cache's (libdyld's `__tlv_get_addr`: every thread-local variable of every process) are rewritten when `dyld_sim` maps it, as dyld3 does for a macOS cache: a branch to a veneer that loads the TSD base from the native TLS slot. System counter reads (`mrs` of CNTVCT/CNTPCT and their self-synchronized forms: JavaScriptCore and VFX in the cache, and any in `dyld_sim`, the images it maps and the main executable, simulator images only) become a second trap, which answers Darling's `mach_absolute_time` (nanoseconds, where Apple silicon counts 24 MHz ticks). The cache's sites are kept in the Darling prefix (`/private/var/db/darling-sysregs/<cache>-<size>-<mtime>`), written by the prefix's first process: never beside the cache, which may be a read-only volume shared by many phones. |
| xnu emulation `sigexc.c`, `sigaction.c` | Darwin's arm64 and x86-64 ABIs let a function keep data in the 128 bytes below its stack pointer (the red zone), and XNU puts a signal's frame below them. Linux puts it at the stack pointer, so a signal whose handler ran on the interrupted stack overwrote what a leaf function of Apple's code kept there. Only the fault signals' handlers started on the alternate stack; now every handler the emulation installs does, and `sigexc_run_app_handler()` moves a handler that did not ask for the alternate stack back to the interrupted one, below the red zone, as it did for faults. |
| xnu emulation `getattrlist_generic.c` (volume attributes) | Two faults in what `getattrlist` packs for a volume. The sizes of five attributes that are packed (extended mount flags, the file system type's name, its subtype, the owner, the space used) were missing from the count of the fixed part, so with any of them asked for the strings began inside it and later fields were written over them: mount point, device and type name came back as garbage. And two attributes were out of XNU's order (`getvolattrlist` in `bsd/vfs/vfs_attrlist.c`): the space used belongs right after the space available, the extended mount flags after the UUID; with either asked for, what follows was read shifted. Now the sizes are counted and both are packed where XNU packs them. |
| xnu emulation `workq_kernreturn.c` (thread requests) | A request for a workqueue thread made while all 64 were in use blocked the requester until one parked. XNU queues such a request and returns. When the busy workers wait for something the requester holds, nothing moves again: SpringBoard's main thread, holding FrontBoard's process bootstrap lock, asked for a thread (a `dispatch_async`, through `kevent_id`) while 60 workers waited for that lock, and from then on no app came to the front (`launch` got no reply; it happened once an app had been launched and closed, as `agent-sim phones up` does to see that a phone is ready). Requests are now queued (with the events they carry) and started as workers park; x86Sim already did this for the constrained pool. |
| xnu emulation `workq_kernreturn.c` (constrained requests) | A request for a constrained workqueue thread (what `dispatch_async` to an ordinary queue asks for) made while every constrained thread was in use still blocked the requester: x86Sim queues such requests, as XNU does, but only for the arm64 processes it translates on an x86 host (`darling_x86sim_arm64`), not on a native arm64 one. SpringBoard's main thread stopped there again, holding the lock its 64 workers waited for, once Safari was launched after Settings (one boot in three), and no launch was answered from then on. The requests are queued on every host now. |
| xnu emulation `mman.c`, `mach_traps.c` (anonymous memory) | Anonymous mappings were made with Linux's commit accounting. XNU has none: a mapping of any size succeeds and costs memory as its pages are touched. With `vm.overcommit_memory` at its default (0), Linux refuses a writable private mapping larger than memory and swap; WebKit's WebContent process makes one when it starts (`Gigacage::ensureGigacage`, under `WTF::initialize`) and traps on the failure, twice, after which WebKit gives up and a `WKWebView` stays empty. `sys_mmap` and the `vm_map` trap's fixed mapping now pass `MAP_NORESERVE` for anonymous memory. Found with Isomer's Storybook WebView story on a 16 GB lease; with the flag the story draws at `vm.overcommit_memory` 0. |
| darlingserver `memory.c` (`vm_map` with a mask) | `vm_map` and `mach_vm_map` of anonymous memory ignored the alignment mask. JavaScriptCore reserves its structure heap with `vm_map` and a mask of 4 GB - 1 (WTF's `tryReserveUncommittedAligned`; the call goes to darlingserver, not through the trap, which did align) and stops the program when the address is not aligned: MobileSafari died at launch (`JSC::StructureMemoryManager`). When the first address is not aligned, a range longer by the alignment is now allocated and the parts before the first aligned address and after the range are given back, as the trap does. |
| xnu emulation `openat.c`, `fsctl.c` | x86Sim's code read `st_mode` at x86-64's `struct stat` offset (24); on arm64 it is at 16, and 24 is `st_uid`. A directory opened with `O_SYMLINK` (and so `O_PATH` on Linux) was never reopened as a readable descriptor, so `getattrlistbulk` on it failed with `EBADF` and installd could not install an app (`getattrlistbulk failed on entry 0`). Reads the arm64 offset on arm64. |
| dyld (Darling's), environment | x86Sim's tools pass a simulator process's `DYLD_*` a second time as `X86SIM_A64_GENV_DYLD_*` for its translator, which hands them to the guest as they are (launchd_sim replaces an app's own `DYLD_INSERT_LIBRARIES` with its job's). Natively nothing did, so x86Sim's XCTest runner never got `libXCTestBundleInject.dylib` into a hosted test's app. Darling's dyld applies them before `dyld_sim` reads the environment. |
| libpthread | The main thread's structure belongs to the dyld that started the process; `dyld_sim`'s left its `thread_id` 0, so error-checking mutexes refused the main thread (`EDEADLK`; backboardd aborted in IOHIDEventSystem). Sets it. |
| mldr (`darling.patch`) | XNU's per-exec `apple[]` strings Darling left as TODOs: `stack_guard`, `malloc_entropy`, `executable_cdhash`, `executable_boothash` (libmalloc's xzone allocator aborts without the last). |
| libnetwork | Did not link on arm64 (nor did CFNetwork or Ruby's bundles): AArch64 GlobalMerge folded the static default contexts its asm aliases name. |

## Smoke test

`smoke/` holds a small iOS-simulator program built with Darling's own ld64 against a stub `libSystem.B.dylib` (no
Apple SDK), and its build script.
