import Foundation

/// Pixel-space bounds for the OM6 control panel. Keep these shared between
/// SwiftUI and the executable viewport regression tests.
enum OsmoViewportLayout {
    static let maximumWidth: CGFloat = 336
    static let maximumHeight: CGFloat = 440
    static let maximumHeaderHeight: CGFloat = 50

    static func panelSize(availableWidth: CGFloat,
                          availableHeight: CGFloat,
                          expanded: Bool) -> CGSize {
        let width = min(max(availableWidth, 0), maximumWidth)
        let fullHeight = min(max(availableHeight, 0), maximumHeight)
        return CGSize(width: width,
                      height: expanded ? fullHeight : min(fullHeight, maximumHeaderHeight))
    }

    static func headerHeight(availableHeight: CGFloat) -> CGFloat {
        min(max(availableHeight, 0), maximumHeaderHeight)
    }
}
