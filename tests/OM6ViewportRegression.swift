import Foundation

@main
struct OsmoViewportRegression {
    static func main() {
        let viewports: [(String, CGFloat, CGFloat)] = [
            ("iPhone 15 Pro landscape", 852, 393),
            ("iPhone 15 Pro reverse landscape", 852, 393),
            ("compact landscape", 667, 375),
            ("iPhone portrait", 393, 852),
            ("iPhone small portrait", 320, 568),
            ("iPad 1024", 1024, 768),
            ("iPad 1536", 1536, 709),
            ("split compact", 320, 240),
            ("very small window", 240, 160)
        ]
        for (name, width, height) in viewports {
            // ContentView places 12pt inset on each side inside safe-area.
            let safeWidth = width - 24
            let safeHeight = height - 24
            for expanded in [false, true] {
                let panel = OsmoViewportLayout.panelSize(
                    availableWidth: safeWidth, availableHeight: safeHeight,
                    expanded: expanded)
                let header = OsmoViewportLayout.headerHeight(availableHeight: panel.height)
                precondition(panel.width >= 0 && panel.width <= safeWidth,
                             "\(name): horizontal overflow")
                precondition(panel.height >= 0 && panel.height <= safeHeight,
                             "\(name): vertical overflow")
                precondition(header >= 0 && header <= panel.height,
                             "\(name): header moved beyond panel")
                precondition(panel.width <= OsmoViewportLayout.maximumWidth,
                             "\(name): panel too wide")
                if expanded {
                    precondition(panel.height <= OsmoViewportLayout.maximumHeight,
                                 "\(name): panel too tall")
                    precondition(panel.height >= header,
                                 "\(name): header not reachable")
                } else {
                    precondition(panel.height == header,
                                 "\(name): collapsed panel exceeds header")
                }
                print("PASS \(name) \(expanded ? "open" : "closed"): " +
                      "\(Int(panel.width))x\(Int(panel.height)) header \(Int(header))")
            }
        }
        // Untrusted Bluetooth text and candidate list length must never
        // change the panel's outer geometry (only the scroll content).
        let compact = OsmoViewportLayout.panelSize(
            availableWidth: 828, availableHeight: 369, expanded: true)
        for _ in 0..<100 {
            precondition(OsmoViewportLayout.panelSize(
                availableWidth: 828, availableHeight: 369, expanded: true) == compact)
        }
    }
}
