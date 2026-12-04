// window_count.swift -- permission-free census of *visible* app windows.
//
// Prints one line per process that currently has at least one visible window:
//     <pid> <visible-window-count>
//
// Calibration: against System Events' "count windows of process", counting
// every layer-0 window runs ~4 too high, because macOS apps keep phantom
// internal windows around (menus, shadows, helpers, 1x1 placeholders).
// Filtering on kCGWindowIsOnscreen made the two agree exactly across a
// 39-process sample, so "onscreen" is what this treats as "the user has this
// window open".
//
// Why not System Events: it needs Accessibility permission, which a launchd
// job does not inherit (it works from a terminal only because the terminal
// was granted it). CoreGraphics window *metadata* needs no permission at all;
// only titles and contents do, and nothing here reads those.
//
// Build: swiftc -O -o window_count window_count.swift

import CoreGraphics
import Foundation

var visible: [Int32: Int] = [:]

let options: CGWindowListOption = [.optionAll, .excludeDesktopElements]
guard let windows = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] else {
    exit(1)
}
for window in windows {
    // Layer 0 is the normal application-window plane; the menu bar, dock,
    // tooltips and shadows live on other layers and are not user windows.
    guard let layer = (window[kCGWindowLayer as String] as? NSNumber)?.intValue,
          layer == 0 else { continue }
    // The discriminator: actually composited on a display right now.
    guard (window[kCGWindowIsOnscreen as String] as? NSNumber)?.boolValue == true else { continue }
    guard let pid = (window[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value else { continue }
    // Zero-sized windows are placeholders, not real windows.
    if let bounds = window[kCGWindowBounds as String] as? [String: Any],
       let width = (bounds["Width"] as? NSNumber)?.doubleValue,
       let height = (bounds["Height"] as? NSNumber)?.doubleValue,
       width >= 1, height >= 1 {
        visible[pid, default: 0] += 1
    }
}

for (pid, count) in visible.sorted(by: { $0.key < $1.key }) {
    print("\(pid) \(count)")
}
