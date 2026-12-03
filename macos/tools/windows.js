// WindowServer's window list, a line a window: owner, pid, layer, on screen or not, alpha, bounds, name.
//   osascript -l JavaScript windows.js        (inside the running system, as root)
ObjC.import('CoreGraphics'); ObjC.import('Foundation');
var list = ObjC.deepUnwrap(ObjC.castRefToObject($.CGWindowListCopyWindowInfo(0, 0)));
var out = [];
for (var i = 0; i < list.length; i++) { var w = list[i]; var b = w.kCGWindowBounds;
  out.push([w.kCGWindowOwnerName, w.kCGWindowOwnerPID, 'layer', w.kCGWindowLayer, 'onscreen', w.kCGWindowIsOnscreen, 'alpha', w.kCGWindowAlpha, b.X, b.Y, b.Width, b.Height, w.kCGWindowName].join(' ')); }
out.join('\n');
