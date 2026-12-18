//
//  DrawnShape.swift
//  leanring-buddy
//
//  Shapes Claude asks the overlay to draw on screen while it explains.
//

import CoreGraphics
import Foundation

/// The geometry of one shape. The coordinate space depends on where the
/// value lives: screenshot pixels right after parsing Claude's reply,
/// global AppKit coordinates once stored on `CompanionManager`, and
/// overlay-local SwiftUI coordinates inside `BlueCursorView`.
enum DrawnShapeKind: Equatable {
    case circle(center: CGPoint, radius: CGFloat)
    case box(rect: CGRect)
    case arrow(start: CGPoint, end: CGPoint)
}

/// A shape ready to render, in global AppKit coordinates.
struct DrawnShape: Identifiable, Equatable {
    let id = UUID()
    let kind: DrawnShapeKind
    let label: String?
    /// The display frame (global AppKit coords) of the screen this shape
    /// belongs to, so only that screen's overlay draws it.
    let displayFrame: CGRect

    /// The smallest rectangle that contains the whole shape, in the same coordinates as `kind`.
    var boundingRect: CGRect {
        switch kind {
        case .circle(let center, let radius):
            return CGRect(x: center.x - radius, y: center.y - radius, width: radius * 2, height: radius * 2)
        case .box(let rect):
            return rect
        case .arrow(let start, let end):
            return CGRect(
                x: min(start.x, end.x),
                y: min(start.y, end.y),
                width: abs(end.x - start.x),
                height: abs(end.y - start.y)
            )
        }
    }
}
