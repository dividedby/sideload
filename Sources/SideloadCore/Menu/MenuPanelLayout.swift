import Foundation

/// The panel's height rule (design section 12). The header and the footer are always visible; the middle (the action card,
/// the strip, the Apps, the add buttons and the doctor result) takes its natural height and scrolls when the whole panel
/// would not fit the screen. The views only measure and draw; the arithmetic is here.
public enum MenuPanelLayout {
    /// Space kept between the panel and the bottom of the screen's visible frame (below the menu bar, above the Dock).
    public static let screenMargin: Double = 24

    /// The height the scrolling middle gets.
    ///
    /// - Parameters:
    ///   - content: the natural height of the middle.
    ///   - header: the pinned header's height.
    ///   - footer: the pinned footer's height (its divider included).
    ///   - spacing: the panel stack's spacing; there are two gaps (header to middle, middle to footer).
    ///   - padding: the panel's padding on each side.
    ///   - screenVisibleHeight: the visible frame's height of the screen the panel is on; `nil` when unknown (a negative, zero or
    ///     non-finite value counts as unknown too), which leaves the middle at its natural height.
    public static func scrollHeight(
        content: Double, header: Double, footer: Double, spacing: Double, padding: Double,
        screenVisibleHeight: Double?
    ) -> Double {
        let natural = content.isFinite ? max(0, content) : 0
        guard let screen = screenVisibleHeight, screen.isFinite, screen > 0 else { return natural }
        let fixed = max(0, header) + max(0, footer) + 2 * spacing + 2 * padding
        let room = screen - screenMargin - fixed
        // No floor: on a screen too short for the chrome the middle shrinks to nothing rather than push the footer off.
        return min(natural, max(0, room))
    }
}
