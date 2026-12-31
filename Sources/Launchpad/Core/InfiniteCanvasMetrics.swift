import CoreGraphics
import Foundation

/// World-space geometry for the non-paged canvas, with a compact cell pitch.
public struct InfiniteCanvasMetrics: Equatable, Sendable {
    public static let columns = 16
    public static let panBoundaryPadding: CGFloat = 200
    public static let spacingScale: CGFloat = 85.0 / 100.0

    // The accepted 1352 × 878 MacBook layout, excluding the canvas margins.
    private static let referenceAvailableSize = CGSize(width: 1192, height: 662)

    /// Share the rendered sprite size with GridMetrics when calculating clear space.
    public static func iconSize(availableSize: CGSize) -> CGFloat {
        let fittingWidth = max(48, (availableSize.width - 28 * CGFloat(columns)) / CGFloat(columns))
        let fittingHeight = max(48, availableSize.height - 48)
        return min(128, min(fittingWidth, fittingHeight)) * 1.5
    }

    public let size: CGSize
    public let itemCount: Int
    public let columnCount: Int
    public let rows: Int
    public let cellWidth: CGFloat
    public let cellHeight: CGFloat
    public let worldSize: CGSize
    public let viewportCenter: CGPoint
    public let availableSize: CGSize
    public let maximumScale: CGFloat
    public let safeInsets: LaunchpadSafeInsets

    private let adaptsToItemCount: Bool
    private let cameraReferenceWorldSize: CGSize
    private let cameraReferenceMaximumScale: CGFloat

    public init(
        size: CGSize,
        itemCount: Int,
        adaptsToItemCount: Bool = false,
        maximumScale: CGFloat = 1,
        safeInsets: LaunchpadSafeInsets = .zero
    ) {
        self.size = size
        self.itemCount = max(itemCount, 0)
        self.maximumScale = max(maximumScale, 1)
        cameraReferenceMaximumScale = max(maximumScale * Self.spacingScale, 1)
        self.safeInsets = safeInsets
        self.adaptsToItemCount = adaptsToItemCount

        let iconSize: CGFloat = 128
        let hInset: CGFloat = 80
        let vInsetTop: CGFloat = 120 + safeInsets.top
        let vInsetBottom: CGFloat = 96 + safeInsets.bottom
        let usableWidth = max(size.width - safeInsets.left - safeInsets.right, 1)
        let availableWidth = max(usableWidth - hInset * 2, 1)
        let availableHeight = max(size.height - vInsetTop - vInsetBottom, 1)
        availableSize = CGSize(width: availableWidth, height: availableHeight)
        viewportCenter = CGPoint(
            x: safeInsets.left + usableWidth * 0.5,
            y: vInsetTop + availableHeight * 0.5
        )

        let idealCellWidth = availableWidth / 6
        let originalCellWidth = min(max(idealCellWidth, iconSize + 28), 220)
        let idealCellHeight = availableHeight / 4
        let originalCellHeight = min(max(idealCellHeight, iconSize + 48), 220)
        let referenceCellWidth = Self.referenceAvailableSize.width / 6 * Self.spacingScale
        let referenceCellHeight = (iconSize + 48) * Self.spacingScale
        let iconGrowth = Self.iconSize(availableSize: availableSize)
            / Self.iconSize(availableSize: Self.referenceAvailableSize)
        // Per-axis logical space accounts for aspect ratio. Keep at least the
        // MacBook clear-space ratio as icons grow, with a 3× ceiling for huge displays.
        let widthGrowth = min(3, max(iconGrowth, availableWidth / Self.referenceAvailableSize.width))
        let heightGrowth = min(3, max(iconGrowth, availableHeight / Self.referenceAvailableSize.height))
        cellWidth = max(originalCellWidth * Self.spacingScale,
                        min(referenceCellWidth, originalCellWidth * Self.spacingScale) * widthGrowth)
        cellHeight = max(originalCellHeight * Self.spacingScale,
                         referenceCellHeight * heightGrowth)
        if adaptsToItemCount {
            rows = max(1, Int(Double(max(itemCount, 1)).squareRoot().rounded()))
            columnCount = max(1, Int(ceil(Double(max(itemCount, 1)) / Double(rows))))
        } else {
            columnCount = Self.columns
            rows = max(1, Int(ceil(Double(max(itemCount, 1)) / Double(columnCount))))
        }
        worldSize = CGSize(
            width: cellWidth * CGFloat(columnCount),
            height: cellHeight * CGFloat(rows)
        )
        // Fit the adapted grid while retaining the original 85% compaction.
        cameraReferenceWorldSize = CGSize(
            width: cellWidth / Self.spacingScale * CGFloat(columnCount),
            height: cellHeight / Self.spacingScale * CGFloat(rows)
        )
    }

    public var fittedScale: CGFloat {
        min(
            cameraReferenceMaximumScale,
            0.92 * min(
                availableSize.width / max(cameraReferenceWorldSize.width, 1),
                availableSize.height / max(cameraReferenceWorldSize.height, 1)
            )
        )
    }

    /// Initial root-canvas scale, preserving the icon size from before grid
    /// compaction. `fittedScale` remains the zoom-out floor for full overview.
    public var viewportFillingScale: CGFloat {
        min(
            cameraReferenceMaximumScale,
            1.06 * max(
                availableSize.width / max(cameraReferenceWorldSize.width, 1),
                availableSize.height / max(cameraReferenceWorldSize.height, 1)
            )
        )
    }

    public func worldCenter(globalIndex: Double) -> CGPoint {
        let lowerIndex = max(0, Int(floor(globalIndex)))
        let upperIndex = max(lowerIndex, Int(ceil(globalIndex)))
        let fraction = CGFloat(globalIndex - floor(globalIndex))
        let lower = worldCenter(index: lowerIndex)
        let upper = worldCenter(index: upperIndex)
        return CGPoint(
            x: lower.x + (upper.x - lower.x) * fraction,
            y: lower.y + (upper.y - lower.y) * fraction
        )
    }

    public func screenCenter(globalIndex: Double, scale: CGFloat, pan: CGPoint) -> CGPoint {
        let world = worldCenter(globalIndex: globalIndex)
        return CGPoint(
            x: viewportCenter.x + pan.x + (world.x - worldSize.width * 0.5) * scale,
            y: viewportCenter.y + pan.y + (world.y - worldSize.height * 0.5) * scale
        )
    }

    public func itemIndex(atTopLeftPoint point: CGPoint, scale: CGFloat, pan: CGPoint) -> Int? {
        guard scale > 0 else { return nil }
        let worldX = (point.x - viewportCenter.x - pan.x) / scale + worldSize.width * 0.5
        let worldY = (point.y - viewportCenter.y - pan.y) / scale + worldSize.height * 0.5
        let row = Int(floor(worldY / cellHeight))
        guard row >= 0, row < rows else { return nil }
        let index: Int
        if adaptsToItemCount {
            let itemsInRow = min(columnCount, max(itemCount - row * columnCount, 0))
            let columnOffset = CGFloat(columnCount - itemsInRow) * cellWidth * 0.5
            let column = Int(floor((worldX - columnOffset) / cellWidth))
            guard column >= 0, column < itemsInRow else { return nil }
            index = row * columnCount + column
        } else {
            let column = Int(floor(worldX / cellWidth))
            guard column >= 0, column < columnCount else { return nil }
            let rowStart = row * columnCount
            let itemsInRow = min(columnCount, max(itemCount - rowStart, 0))
            guard column < itemsInRow else { return nil }
            index = rowStart + column
        }
        return index < itemCount ? index : nil
    }

    public func clampedPan(_ proposed: CGPoint, scale: CGFloat) -> CGPoint {
        // Let the outer canvas edge travel into the viewport, leaving a useful
        // blank working margin while the last row/column remains visible.
        let limitX = max(0, (worldSize.width * scale - availableSize.width) * 0.5)
            + Self.panBoundaryPadding
        let limitY = max(0, (worldSize.height * scale - availableSize.height) * 0.5)
            + Self.panBoundaryPadding
        return CGPoint(
            x: min(max(proposed.x, -limitX), limitX),
            y: min(max(proposed.y, -limitY), limitY)
        )
    }

    /// Keep the same grid location under the previous viewport center after
    /// the world size, cell pitch, or item count changes. Reorder, grouping,
    /// and window resize must not rewrite the user's zoom.
    public func cameraPreservingGridPoint(
        from old: InfiniteCanvasMetrics,
        scale: CGFloat,
        pan: CGPoint,
        minimumScale: CGFloat,
        maximumScale: CGFloat
    ) -> (scale: CGFloat, pan: CGPoint) {
        let oldWorld = old.worldPoint(
            atScreenPoint: old.viewportCenter,
            scale: scale,
            pan: pan
        )
        let grid = old.gridPoint(forWorldPoint: oldWorld)
        let newWorld = worldPoint(forGridPoint: grid)
        let viewportChanged = size != old.size || safeInsets != old.safeInsets
        // An overview stays fitted when switching screens; a manually zoomed
        // canvas retains its zoom and the grid point under the viewport center.
        let wasFitted = abs(scale - max(old.fittedScale, 0.12)) < 0.0001
        let proposedScale = viewportChanged && wasFitted ? max(fittedScale, 0.12) : scale
        var newScale = min(max(proposedScale, minimumScale), maximumScale)
        let usableWidth = size.width - safeInsets.left - safeInsets.right
        let addsScreenMargins = viewportChanged && adaptsToItemCount
            && usableWidth > Self.referenceAvailableSize.width + 160
        let sideInset = min(160, 80 + max(0, usableWidth - 1352) * 0.08)
        let spriteSize = Self.iconSize(availableSize: availableSize)
        let contentWidth = cellWidth * CGFloat(columnCount - 1) + spriteSize
        if addsScreenMargins {
            // Retain zoom where possible, but fit the outer icon edges inside
            // balanced side margins when moving an enlarged canvas to a wide screen.
            newScale = min(newScale, max(minimumScale, (usableWidth - sideInset * 2) / contentWidth))
        }
        var newPan = clampedPan(
            self.pan(placing: newWorld, atScreenPoint: viewportCenter, scale: newScale),
            scale: newScale
        )
        if addsScreenMargins {
            let horizontalRoom = max(0, (usableWidth - contentWidth * newScale) * 0.5 - sideInset)
            newPan.x = min(max(newPan.x, -horizontalRoom), horizontalRoom)
            let firstCenter = screenCenter(globalIndex: 0, scale: newScale, pan: .zero)
            // The remaining rows stay scrollable; the first row starts below the search field.
            newPan.y = max(newPan.y, safeInsets.top + 144 + spriteSize * newScale * 0.5 - firstCenter.y)
        }
        return (newScale, newPan)
    }

    func worldPoint(atScreenPoint screen: CGPoint, scale: CGFloat, pan: CGPoint) -> CGPoint {
        let safeScale = max(scale, 0.0001)
        return CGPoint(
            x: (screen.x - viewportCenter.x - pan.x) / safeScale + worldSize.width * 0.5,
            y: (screen.y - viewportCenter.y - pan.y) / safeScale + worldSize.height * 0.5
        )
    }

    func gridPoint(forWorldPoint world: CGPoint) -> CGPoint {
        CGPoint(
            x: world.x / max(cellWidth, 1),
            y: world.y / max(cellHeight, 1)
        )
    }

    func worldPoint(forGridPoint grid: CGPoint) -> CGPoint {
        CGPoint(x: grid.x * cellWidth, y: grid.y * cellHeight)
    }

    func pan(placing worldPoint: CGPoint, atScreenPoint screen: CGPoint, scale: CGFloat) -> CGPoint {
        CGPoint(
            x: screen.x - viewportCenter.x - (worldPoint.x - worldSize.width * 0.5) * scale,
            y: screen.y - viewportCenter.y - (worldPoint.y - worldSize.height * 0.5) * scale
        )
    }

    private func worldCenter(index: Int) -> CGPoint {
        let column = index % columnCount
        let row = index / columnCount
        let itemsInRow = min(columnCount, max(itemCount - row * columnCount, 0))
        let columnOffset = adaptsToItemCount
            ? CGFloat(columnCount - itemsInRow) * cellWidth * 0.5
            : 0
        return CGPoint(
            x: columnOffset + cellWidth * (CGFloat(column) + 0.5),
            y: cellHeight * (CGFloat(row) + 0.5)
        )
    }
}
