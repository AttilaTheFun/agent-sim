// How long waits of 1.5 s really take, by the way they wait. On 2026-12-01: the sleep, the run loop and the timer
// were exact; the condition wait came back after ~35 ms, which was a signal interrupting it (JavaScriptCore
// suspending the thread; Darling does that with a signal), a spurious wakeup that pthread allows, not a timeout.
//   osascript -l JavaScript timers.js        (inside the running system)
ObjC.import('Foundation');
var out = [];
function t(name, f) { var a = Date.now(); f(); out.push(name + ': ' + (Date.now() - a) + ' ms'); }
t('NSThread sleep 1.5', function () { $.NSThread.sleepForTimeInterval(1.5); });
t('runloop runUntilDate 1.5', function () { $.NSRunLoop.currentRunLoop.runUntilDate($.NSDate.dateWithTimeIntervalSinceNow(1.5)); });
t('NSCondition waitUntilDate 1.5', function () { var c = $.NSCondition.alloc.init; c.lock; c.waitUntilDate($.NSDate.dateWithTimeIntervalSinceNow(1.5)); c.unlock; });
t('NSTimer on runloop 1.5', function () { var fired = false; $.NSTimer.scheduledTimerWithTimeIntervalRepeatsBlock(1.5, false, function () { fired = true; }); var end = Date.now() + 6000; while (!fired && Date.now() < end) $.NSRunLoop.currentRunLoop.runModeBeforeDate($.NSDefaultRunLoopMode, $.NSDate.dateWithTimeIntervalSinceNow(0.2)); });
out.join('\n');
