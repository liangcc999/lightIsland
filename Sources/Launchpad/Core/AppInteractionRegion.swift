import CoreGraphics
import Foundation

/// The visible hover plate and its clickable area, in top-left view coordinates.
public struct AppInteractionRegion {
    public let rect: CGRect

    public init(
        iconCenter: CGPoint,
        iconSize: CGFloat,
        labelSize: CGSize = .zero,
        iconContentInset: CGFloat = 0,
        labelBottomInset: CGFloat = 0
    ) {
        let labelGap: CGFloat = labelSize.height > 0 ? 6 : 0
        let width = max(iconSize, labelSize.width) + 20
        // Native icons and the text atlas contain transparent padding. Balance
        // the visible icon's top gap against the visible label's bottom gap.
        let top = iconCenter.y - iconSize * 0.5 + iconContentInset
            - 8 - (labelSize.height > 0 ? labelBottomInset : iconContentInset)
        let bottom = iconCenter.y + iconSize * 0.5 + labelGap + labelSize.height + 8
        rect = CGRect(
            x: iconCenter.x - width * 0.5,
            y: top,
            width: width,
            height: bottom - top
        )
    }

    public func contains(_ point: CGPoint) -> Bool {
        guard rect.width > 0, rect.height > 0 else { return false }
        // Match the hover fragment shader's rounded rectangle, including corners.
        let qx = abs((point.x - rect.midX) / rect.width) - 0.34
        let qy = abs((point.y - rect.midY) / rect.height) - 0.34
        let distance = hypot(max(qx, 0), max(qy, 0)) + min(max(qx, qy), 0) - 0.16
        return distance <= 0
    }
}
