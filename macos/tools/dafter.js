// libdispatch's timers themselves (what Swift's sleeps arm): dispatch_after_f on the uptime and the continuous clock,
// and a timer source with a leeway as Swift's runtime makes one, each due in 1.5 s. Their handler is
// dispatch_semaphore_signal itself, found with dlsym, so no block is needed; the time until the semaphore's wait
// (8 s at most) ends is the time the timer took. All three took 1.5 s on 2026-12-01 (the wait's result prints as a
// number other than 0 through this bridge even when the semaphore was signalled: go by the time).
//   osascript -l JavaScript dafter.js        (inside the running system)
ObjC.import('Foundation');
ObjC.bindFunction('dlsym', ['void *', ['long', 'char *']]);
ObjC.bindFunction('dispatch_time', ['unsigned long long', ['unsigned long long', 'long long']]);
ObjC.bindFunction('dispatch_semaphore_create', ['void *', ['long']]);
ObjC.bindFunction('dispatch_semaphore_wait', ['long', ['void *', 'unsigned long long']]);
ObjC.bindFunction('dispatch_get_global_queue', ['void *', ['long', 'unsigned long']]);
ObjC.bindFunction('dispatch_after_f', ['void', ['unsigned long long', 'void *', 'void *', 'void *']]);
ObjC.bindFunction('dispatch_source_create', ['void *', ['void *', 'unsigned long', 'unsigned long', 'void *']]);
ObjC.bindFunction('dispatch_set_context', ['void', ['void *', 'void *']]);
ObjC.bindFunction('dispatch_source_set_event_handler_f', ['void', ['void *', 'void *']]);
ObjC.bindFunction('dispatch_source_set_timer', ['void', ['void *', 'unsigned long long', 'unsigned long long', 'unsigned long long']]);
ObjC.bindFunction('dispatch_resume', ['void', ['void *']]);
var out = [];
var signal = $.dlsym(-2, 'dispatch_semaphore_signal');
var timerType = $.dlsym(-2, '_dispatch_source_type_timer');
var q = $.dispatch_get_global_queue(0, 0);
function measure(name, arm) {
  var s = $.dispatch_semaphore_create(0); var a = Date.now(); arm(s);
  var r = $.dispatch_semaphore_wait(s, $.dispatch_time(0, 8000000000));
  out.push(name + ': ' + (Date.now() - a) + ' ms (wait result ' + r + ')');
}
try { measure('dispatch_after_f(NOW + 1.5 s)', function (s) { $.dispatch_after_f($.dispatch_time(0, 1500000000), q, s, signal); }); } catch (e) { out.push('after: ' + e); }
try { measure('dispatch_after_f(monotonic NOW + 1.5 s)', function (s) { $.dispatch_after_f($.dispatch_time(9223372036854775808, 1500000000), q, s, signal); }); } catch (e) { out.push('after mono: ' + e); }
try { measure('timer source(NOW + 1.5 s, leeway 1 s)', function (s) { var t = $.dispatch_source_create(timerType, 0, 0, q); $.dispatch_set_context(t, s); $.dispatch_source_set_event_handler_f(t, signal); $.dispatch_source_set_timer(t, $.dispatch_time(0, 1500000000), 18446744073709551615, 1000000000); $.dispatch_resume(t); }); } catch (e) { out.push('source: ' + e); }
out.join('\n');
