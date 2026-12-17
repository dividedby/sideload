import Testing

@testable import SideloadCore

@Suite struct MenuPanelLayoutTests {
    /// Fixed chrome here: header 30 + footer 150 + 2 gaps of 12 + 2 paddings of 14 = 232; screen 900 less the 24 margin
    /// leaves 644 for the middle.
    private func height(content: Double, screen: Double?) -> Double {
        MenuPanelLayout.scrollHeight(
            content: content, header: 30, footer: 150, spacing: 12, padding: 14,
            screenVisibleHeight: screen)
    }

    @Test func middleKeepsItsNaturalHeightWhenThePanelFits() {
        #expect(height(content: 400, screen: 900) == 400)
        #expect(height(content: 644, screen: 900) == 644)
    }

    @Test func middleIsCappedSoThePanelStaysInsideTheScreen() {
        #expect(height(content: 645, screen: 900) == 644)
        #expect(height(content: 5000, screen: 900) == 644)
    }

    @Test func footerStaysOnScreenOnAShortScreen() {
        // 300 - 24 - 232 leaves 44 for the middle.
        #expect(height(content: 5000, screen: 300) == 44)
        // Content smaller than the room stays small: no blank space.
        #expect(height(content: 30, screen: 300) == 30)
        // Chrome alone is taller than the screen: nothing is left for the middle.
        #expect(height(content: 5000, screen: 200) == 0)
    }

    @Test(arguments: [nil, -900, 0, .nan, .infinity] as [Double?])
    func unknownOrUnusableScreenLeavesTheNaturalHeight(screen: Double?) {
        #expect(height(content: 5000, screen: screen) == 5000)
    }

    @Test(arguments: [-10.0, Double.nan, Double.infinity])
    func unusableContentHeightIsZero(content: Double) {
        #expect(height(content: content, screen: 900) == 0)
    }
}
