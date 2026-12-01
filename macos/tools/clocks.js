// Every clock a program can read, side by side, now and a second later: they should agree (nanoseconds since boot)
// and advance by a second. They did on 2026-12-01.
//   osascript -l JavaScript clocks.js        (inside the running system)
ObjC.import('Foundation');
ObjC.bindFunction('mach_absolute_time', ['unsigned long long', []]);
ObjC.bindFunction('mach_continuous_time', ['unsigned long long', []]);
ObjC.bindFunction('mach_approximate_time', ['unsigned long long', []]);
ObjC.bindFunction('mach_continuous_approximate_time', ['unsigned long long', []]);
ObjC.bindFunction('clock_gettime_nsec_np', ['unsigned long long', ['int']]);
var out = [];
function row() {
  out.push('mach_absolute_time ' + $.mach_absolute_time());
  out.push('mach_continuous_time ' + $.mach_continuous_time());
  out.push('mach_approximate_time ' + $.mach_approximate_time());
  out.push('mach_continuous_approximate_time ' + $.mach_continuous_approximate_time());
  var names = {0: 'REALTIME', 4: 'MONOTONIC_RAW', 5: 'MONOTONIC_RAW_APPROX', 6: 'MONOTONIC', 8: 'UPTIME_RAW', 9: 'UPTIME_RAW_APPROX'};
  for (var k in names) out.push('clock_gettime_nsec_np ' + names[k] + ' ' + $.clock_gettime_nsec_np(parseInt(k)));
  out.push('systemUptime ' + $.NSProcessInfo.processInfo.systemUptime);
}
row(); $.NSThread.sleepForTimeInterval(1.0); out.push('--- 1 s later'); row();
out.join('\n');
