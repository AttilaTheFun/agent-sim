// A mouse click at a point of the screen, posted as a synthetic event (there is no HID device yet).
//   osascript -l JavaScript click.js <x> <y>   (inside the running system, as root)
// WindowServer takes such events only from programs TCC lets post them: grant-events.sh, once a boot.
ObjC.import('CoreGraphics');
function click(x, y) {
  var p = $.CGPointMake(x, y);
  $.CGEventPost($.kCGHIDEventTap, $.CGEventCreateMouseEvent(null, $.kCGEventMouseMoved, p, $.kCGMouseButtonLeft));
  delay(0.5);
  $.CGEventPost($.kCGHIDEventTap, $.CGEventCreateMouseEvent(null, $.kCGEventLeftMouseDown, p, $.kCGMouseButtonLeft));
  delay(0.2);
  $.CGEventPost($.kCGHIDEventTap, $.CGEventCreateMouseEvent(null, $.kCGEventLeftMouseUp, p, $.kCGMouseButtonLeft));
}
var a = $.NSProcessInfo.processInfo.arguments;
click(parseFloat(ObjC.unwrap(a.objectAtIndex(4))), parseFloat(ObjC.unwrap(a.objectAtIndex(5))));
"clicked";
