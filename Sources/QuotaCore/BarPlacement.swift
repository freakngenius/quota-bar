import CoreGraphics

/// Where the bar goes, worked out without any window so it can be tested.
public enum BarPlacement {
    /// The screen that shows the most of the bar. Its middle can be off every screen when it is dropped at an edge.
    public static func screen(for bar: CGRect, in screens: [CGRect]) -> Int? {
        func shared(_ index: Int) -> CGFloat {
            let part = screens[index].intersection(bar)
            return part.isNull ? 0 : part.width * part.height
        }
        return screens.indices.filter { shared($0) > 0 }.max { shared($0) < shared($1) }
    }

    public static func inside(_ area: CGRect, origin: CGPoint, size: CGSize) -> CGPoint {
        CGPoint(
            x: min(max(origin.x, area.minX), area.maxX - size.width), y: min(max(origin.y, area.minY), area.maxY - size.height))
    }

    /// The corner nearest to the screen's corner stays put.
    public static func turned(_ old: CGRect, to size: CGSize, in area: CGRect) -> CGRect {
        CGRect(
            x: old.midX > area.midX ? old.maxX - size.width : old.minX,
            y: old.midY > area.midY ? old.maxY - size.height : old.minY, width: size.width, height: size.height)
    }
}
