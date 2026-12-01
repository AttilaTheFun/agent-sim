// libdispatch's timed waits on each of its clocks: a semaphore nobody signals, waited on for 1.5 s by the uptime
// clock, the wall clock and the continuous ("monotonic") clock, which Swift's Task.sleep uses. A wait that comes
// back at once means libdispatch takes that clock's deadline for already past. All three were exact on 2026-12-01 (written for
// WallpaperAgent's watchdogs, which time out in the millisecond they start).
//   osascript -l JavaScript dtime.js        (inside the running system)
ObjC.import('Foundation');
ObjC.bindFunction('dispatch_time', ['unsigned long long', ['unsigned long long', 'long long']]);
ObjC.bindFunction('dispatch_walltime', ['unsigned long long', ['void *', 'long long']]);
ObjC.bindFunction('dispatch_semaphore_create', ['void *', ['long']]);
ObjC.bindFunction('dispatch_semaphore_wait', ['long', ['void *', 'unsigned long long']]);
var out = [];
function wait(name, when) {
  var s = $.dispatch_semaphore_create(0); var a = Date.now(); var r = $.dispatch_semaphore_wait(s, when);
  out.push(name + ': time 0x' + Number(when).toString(16) + ', waited ' + (Date.now() - a) + ' ms, result ' + r);
}
try { wait('dispatch_time(NOW, 1.5 s)', $.dispatch_time(0, 1500000000)); } catch (e) { out.push('NOW: ' + e); }
try { wait('dispatch_walltime(NULL, 1.5 s)', $.dispatch_walltime(null, 1500000000)); } catch (e) { out.push('wall: ' + e); }
try { wait('dispatch_time(MONOTONICTIME_NOW, 1.5 s)', $.dispatch_time(9223372036854775808, 1500000000)); } catch (e) { out.push('mono: ' + e); }
out.join('\n');
