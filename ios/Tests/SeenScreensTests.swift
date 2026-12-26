import agtermCore
import SwiftUI
import Testing
import UIKit
@testable import agterm

@MainActor
struct SeenScreensTests {
    private static let clear = "\u{1b}[2J\u{1b}[H"

    private func read(_ terminal: VTerminal) -> [[String]] { terminal.recentScreens.screens }

    private func frame(_ lines: [String]) -> VTFrame {
        let terminal = VTerminal(cols: 20, rows: lines.count)
        terminal.feed(Data(lines.joined(separator: "\r\n").utf8))
        return terminal.frame()
    }

    private func cell(_ text: String) -> VTFrame {
        VTFrame(cols: 1, rows: 1, cells: [[VTCell(text: text)]], wraps: [false], foreground: 0xffffff, background: 0)
    }

    private func drawing(_ screen: TerminalScreen) -> TerminalHost {
        let host = TerminalHost()
        host.attach(screen)
        host.canvas.place(in: CGSize(width: 320, height: 200))
        screen.redraw = { [weak host, weak screen] in
            guard let canvas = host?.canvas else { return }
            canvas.terminal = screen?.terminal
            _ = UIGraphicsImageRenderer(size: canvas.bounds.size).image { _ in canvas.draw(canvas.bounds) }
        }
        return host
    }

    @Test func aDropKeepsEveryScreenShownAndTheLastOneNotYetDrawn() {
        let screen = TerminalScreen(cols: 20, rows: 6)
        var time = 0.0
        screen.now = { time }
        let host = drawing(screen)
        screen.feed(Data("\u{1b}[?1049h\(Self.clear)A1\r\nA2\r\nA3\r\n1s".utf8))
        time = 1
        screen.openInput(typed: { _ in }, gesture: { _ in })
        time = 2
        screen.feed(Data("\u{1b}[4;1H2s".utf8))
        time = 3
        screen.feed(Data("\(Self.clear)B1\r\nB2".utf8))
        host.covered = true
        time = 4
        screen.feed(Data("\(Self.clear)under a card".utf8))
        host.covered = false
        screen.feed(Data(Self.clear.utf8))
        screen.redraw = {}
        screen.feed(Data("\(Self.clear)C1\r\nC2".utf8))
        screen.closeInput()

        #expect(read(screen.terminal) == [["A1", "A2", "A3", "2s"], ["B1", "B2"], ["C1", "C2"]])

        screen.feed(Data("\u{1b}[?1049l".utf8))
        #expect(screen.terminal.seen.screens.isEmpty)
        screen.feed(Data("\u{1b}[?1049h\(Self.clear)next".utf8))
        #expect(read(screen.terminal) == [["next"]])
    }

    @Test func scrollingByOneLineLosesNoLineAndTakesFewScreens() {
        var seen = SeenScreens()
        for top in 0..<30 { seen.note(frame((top..<top + 10).map { "line \($0)" }), at: Double(top)) }

        let screens = seen.ending(with: frame((30..<40).map { "line \($0)" }))
        #expect(Set(screens.joined()) == Set((0..<40).map { "line \($0)" }))
        #expect(screens.count <= 6)
    }

    @Test func twoMenusInOneFrameAreBothKept() {
        let shared = (0..<12).map { "shared \($0)" }
        let menus = ["a", "b"].map { name in shared + (0..<8).map { "\(name) \($0)" } }
        var seen = SeenScreens()
        seen.note(frame(menus[0]), at: 0)

        #expect(seen.ending(with: frame(menus[1])) == menus)
    }

    @Test func aStatusChangeKeepsTheFailureEvenWhenTheRestOfTheScreenStaysStill() {
        let pages = ["Job failed", "Job restarted"].map { ["build", "test", $0, "details", "log"] }
        var seen = SeenScreens()
        seen.note(frame(pages[0]), at: 0)
        seen.note(frame(pages[1]), at: 180)
        #expect(seen.ending(with: nil) == pages)
    }

    @Test func textTheTerminalHidesStaysHidden() {
        let screen = TerminalScreen(cols: 12, rows: 5)
        screen.feed(Data("\u{1b}[8mkey\u{1b}[0m ok\r\n\u{1b}[30;40msame\u{1b}[0m!\r\n\u{1b}[38;2;0;0;0mlow\u{1b}[0m\r\n你x".utf8))
        #expect(read(screen.terminal) == [["    ok", "    !", "low", "你x"]])

        let png = UIGraphicsImageRenderer(size: CGSize(width: 16, height: 16)).pngData { context in
            UIColor.red.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 16, height: 16))
        }
        let covered = TerminalScreen(cols: 4, rows: 3)
        covered.feed(Data("abcd\u{1b}[H\u{1b}_Ga=T,q=2,f=100,z=1,c=2,r=1;\(png.base64EncodedString())\u{1b}\\".utf8))
        #expect(read(covered.terminal) == [["  cd"]])
    }

    @Test func aLongSessionStaysWithinItsLimits() {
        var many = SeenScreens(), large = SeenScreens()
        for index in 0..<40 { many.note(cell("screen \(index)"), at: Double(index)) }
        for index in 0..<6 { large.note(cell(String(repeating: "x", count: 100_000) + "\(index)"), at: Double(index)) }

        #expect(many.screens.count == SeenScreens.limit)
        #expect(many.screens.last == ["screen 38"])
        #expect(large.screens.count == 2)

        let before = many.ending(with: nil)
        let giant = cell(String(repeating: "я", count: 140_000))
        #expect(many.ending(with: giant) == before)
        many.note(giant, at: 41)
        many.note(cell("later"), at: 42)
        #expect(many.screens == before)
    }

    @Test func reconnectsKeepTheScreensUntilTheOtherSideIsShown() async throws {
        let harness = PaneSessionTests.Harness(panes: 2)
        await harness.live()
        let screen = harness.pane.screen
        var time = 0.0
        screen.now = { time }
        let host = drawing(screen)
        screen.release()
        harness.attach.print("\u{1b}[?1049h\(Self.clear)A")
        time = 1
        harness.attach.print("\(Self.clear)B")
        time = 2
        harness.attach.print(Self.clear)
        #expect(screen.terminal.isBlank)
        harness.attach.end(.lost("reset"))
        await settle()
        #expect(read(screen.terminal) == [["A"], ["B"]])

        for failures in 1...2 {
            harness.clock.fire(RemoteRetryBackoff.delay(afterFailures: failures))
            await settle()
            #expect(harness.attaches.count == failures + 1)
            harness.attach.end(.lost("reset"))
            await settle()
            #expect(read(screen.terminal) == [["A"], ["B"]])
        }

        harness.clock.fire(RemoteRetryBackoff.delay(afterFailures: 3))
        await settle()
        let reader = screen.terminal
        harness.attach.role("leader", 2)
        harness.attach.print("\u{1b}[H")
        harness.attach.print(Self.clear)
        #expect(!harness.pane.inputOpen)
        #expect(harness.pane.reconnecting)
        #expect(screen.terminal === reader)
        harness.attach.end(.lost("reset"))
        #expect(harness.pane.reconnecting)
        #expect(screen.terminal === reader)
        await settle()
        harness.clock.fire(RemoteRetryBackoff.delay(afterFailures: 1))
        await settle()
        harness.attach.role("leader", 3)
        harness.attach.print("\u{1b}[?1049h\(Self.clear)C")
        #expect(!harness.pane.reconnecting)
        #expect(read(screen.terminal) == [["A"], ["B"], ["C"]])
        harness.attach.end(.lost("reset"))
        #expect(read(screen.terminal) == [["A"], ["B"], ["C"]])
        await settle()
        harness.clock.fire(RemoteRetryBackoff.delay(afterFailures: 1))
        await settle()
        #expect(harness.attaches.count == 6)
        #expect(read(screen.terminal) == [["A"], ["B"], ["C"]])

        let other = try #require(harness.pane.panes.last)
        await harness.pane.switchPane(to: other.identity)
        #expect(read(screen.terminal).isEmpty)
        withExtendedLifetime(host) {}
    }

    @Test func aQuietAttachKeepsHistoryAcrossAControlSequenceBeforeItsFirstFullScreen() async {
        let harness = PaneSessionTests.Harness()
        await harness.live()
        let screen = harness.pane.screen
        let host = drawing(screen)
        screen.release()
        harness.attach.print("\u{1b}[?1049h\(Self.clear)A")
        harness.attach.print("\(Self.clear)B")
        harness.attach.end(.lost("reset"))
        harness.pane.grid(cols: 60, rows: 18)
        harness.attach.role("leader", 2)
        await settle()
        harness.clock.fire(PaneSession.quiet)
        await settle()
        #expect(harness.pane.inputOpen)
        harness.attach.print("\u{1b}[H")
        harness.attach.print("\u{1b}[?1049h\(Self.clear)C")
        harness.attach.end(.lost("reset"))
        #expect(PaneView.history(for: harness.pane, covered: false) == [["A"], ["B"], ["C"]])
        withExtendedLifetime(host) {}
    }

    @Test func fullScreenOutputIsVisibleWhileTheHostStillOwesAnAcknowledgement() async {
        let harness = PaneSessionTests.Harness()
        harness.holdPresence = true
        await harness.live()
        let screen = harness.pane.screen
        let host = drawing(screen)
        screen.release()
        harness.attach.print("\u{1b}[?1049h\(Self.clear)A")
        harness.attach.print("\(Self.clear)B")
        #expect(!screen.open)
        harness.attach.end(.lost("reset"))
        #expect(read(screen.terminal) == [["A"], ["B"]])
        withExtendedLifetime(host) {}
    }

    @Test func theReaderOffersOneScreenUnderTheBannerOnlyWhileUncovered() async {
        let harness = PaneSessionTests.Harness()
        await harness.live()
        harness.attach.print("\u{1b}[?1049h\(Self.clear)single")
        #expect(PaneView.history(for: harness.pane, covered: false) == nil)
        harness.attach.end(.lost("reset"))
        #expect(PaneView.history(for: harness.pane, covered: false) == [["single"]])
        #expect(PaneView.history(for: harness.pane, covered: true) == nil)
    }

    @Test func anUndrawnFrameSurvivesAFeedUnderACover() {
        let screen = TerminalScreen(cols: 20, rows: 5)
        let host = drawing(screen)
        screen.openInput(typed: { _ in }, gesture: { _ in })
        screen.feed(Data("\u{1b}[?1049hA".utf8))
        screen.redraw = {}
        screen.feed(Data("\(Self.clear)B".utf8))
        host.covered = true
        screen.feed(Data("\(Self.clear)C".utf8))
        screen.closeInput()
        #expect(read(screen.terminal) == [["A"], ["B"]])
        withExtendedLifetime(host) {}
    }

    @Test(arguments: [false, true])
    func aCoverInTheSessionHidesOutputEvenBeforeTheViewUpdates(page: Bool) async {
        let harness = PaneSessionTests.Harness()
        await harness.typing()
        defer { harness.pane.pages.takeDown() }
        let screen = harness.pane.screen
        let host = drawing(screen)
        screen.release()
        harness.attach.print("\u{1b}[?1049h\(Self.clear)visible")
        if page {
            harness.page(.url("http://127.0.0.1:1/"))
        } else {
            harness.offer()
        }
        #expect(!host.covered)
        #expect(!screen.open)
        harness.attach.print("\(Self.clear)covered")
        screen.redraw()
        harness.attach.end(.lost("reset"))
        #expect(read(screen.terminal) == [["visible"]])
        withExtendedLifetime(host) {}
    }

    @Test func movingTheCursorDoesNotRevealTheLastOutputUnderTheEditor() {
        let screen = TerminalScreen(cols: 20, rows: 5)
        let host = drawing(screen)
        screen.openInput(typed: { _ in }, gesture: { _ in })
        screen.feed(Data("\u{1b}[?1049hvisible".utf8))
        host.covered = true
        screen.feed(Data("\(Self.clear)covered".utf8))
        host.covered = false
        let draw = screen.redraw
        screen.redraw = {}
        screen.feed(Data("\u{1b}[1;1H".utf8))
        #expect(read(screen.terminal) == [["visible"]])
        draw()
        #expect(read(screen.terminal) == [["visible"], ["covered"]])
        withExtendedLifetime(host) {}
    }

    @Test func coveredOutputNeverEntersHistoryEvenIfTheCoverLiftsBeforeTheNewAttach() {
        let screen = TerminalScreen(cols: 20, rows: 5)
        let host = drawing(screen)
        screen.openInput(typed: { _ in }, gesture: { _ in })
        screen.feed(Data("\u{1b}[?1049hvisible".utf8))
        host.covered = true
        screen.feed(Data("\(Self.clear)covered".utf8))
        screen.closeInput()
        host.covered = false
        #expect(read(screen.terminal) == [["visible"]])

        screen.prepare(cols: 20, rows: 5)
        screen.attached()
        screen.feed(Data("\u{1b}[?1049hback".utf8))
        screen.release()
        screen.openInput(typed: { _ in }, gesture: { _ in })
        screen.closeInput()
        #expect(read(screen.terminal) == [["visible"], ["back"]])
        withExtendedLifetime(host) {}
    }

    @Test func oneScreenIsReadableEvenIfTheBannerTakesItsLastRow() {
        let terminal = VTerminal(cols: 20, rows: 4)
        terminal.feed(Data("\u{1b}[?1049h".utf8))
        #expect(read(terminal).isEmpty)
        terminal.feed(Data("first\r\nsecond\r\nthird\r\nlast".utf8))
        #expect(read(terminal) == [["first", "second", "third", "last"]])
        terminal.seen.note(terminal.frame(), at: 0)
        terminal.feed(Data(Self.clear.utf8))
        #expect(read(terminal) == [["first", "second", "third", "last"]])
    }

    @Test func silentAttachesKeepHistoryAndTheUndrawnLastScreenUntilTheFirstPrimaryOutput() {
        let screen = TerminalScreen(cols: 20, rows: 5)
        screen.feed(Data("\u{1b}[?1049hfirst".utf8))
        let original = screen.terminal
        original.seen.note(original.frame(), at: 0)
        screen.feed(Data("\(Self.clear)second".utf8))
        for _ in 0..<2 {
            screen.prepare(cols: 20, rows: 5)
            screen.attached()
            screen.adopt()
            #expect(read(screen.terminal) == [["first"], ["second"]])
        }
        #expect(screen.terminal !== original)
        screen.feed(Data("shell".utf8))
        #expect(screen.terminal.seen.isEmpty)
        #expect(read(screen.terminal) == [["shell"]])
    }

    @Test(arguments: [false, true])
    func aWideRowKeepsItsHeightAtBothReadingSizes(fits: Bool) async throws {
        let terminal = VTerminal(cols: 200, rows: 40)
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        defer { window.isHidden = true }
        func measure(_ text: String) async throws -> CGSize {
            let lines = Array(repeating: text, count: terminal.rows)
            let reader = EarlierScreens(terminal: terminal, screens: [lines], fits: fits, switchPane: nil, paneBefore: false)
            let controller = UIHostingController(rootView: reader.frame(width: 320, height: 180))
            window.rootViewController = controller
            window.isHidden = false
            try #require(await eventually(3) {
                guard let scroll = scrollView(in: controller.view) else { return false }
                return scroll.bounds.width == 320 && scroll.contentSize.height > 0
            })
            let scroll = try #require(scrollView(in: controller.view))
            return scroll.contentSize
        }
        let narrow = try await measure("x")
        let wide = try await measure(String(repeating: "x", count: terminal.cols))
        #expect(wide.height == narrow.height)
        if fits {
            #expect(wide.width <= 320)
        } else {
            #expect(wide.width > 320)
        }
    }

    @Test(arguments: [1, 2], [false, true])
    func wideScreensOpenAtTheNewestAndLeaveTheSplitSwipeItsSide(count: Int, fits: Bool) async throws {
        let terminal = VTerminal(cols: 200, rows: 40)
        let wide = String(repeating: "x", count: 200)
        func page(_ name: String) -> String { ([wide] + (1..<40).map { "\(name) \($0)" }).joined(separator: "\r\n") }
        terminal.feed(Data("\u{1b}[?1049h\(Self.clear)\(page("a"))".utf8))
        if count == 2 {
            terminal.seen.note(terminal.frame(), at: 0)
            terminal.feed(Data("\(Self.clear)\(page("b"))".utf8))
        }
        #expect(read(terminal).count == count)
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        let reader = EarlierScreens(terminal: terminal, screens: read(terminal), fits: fits, switchPane: { _ in }, paneBefore: true)
        let controller = UIHostingController(rootView: reader.frame(width: 320, height: 180))
        window.rootViewController = controller
        window.isHidden = false
        defer { window.isHidden = true }

        try #require(await eventually(3) {
            guard let scroll = scrollView(in: controller.view), scroll.contentSize.width > 0, scroll.bounds.width > 0,
                  scroll.gestureRecognizers?.contains(where: { ($0.delegate as? PageSwipe)?.keepsBack == true }) == true else { return false }
            let middle = CGPoint(x: scroll.bounds.midX, y: scroll.bounds.midY)
            let older = PageSwipe.scrolls(scroll, at: middle, by: 1)
            let further = PageSwipe.scrolls(scroll, at: middle, by: -1)
            if fits { return !older && !further }
            let end = scroll.contentSize.height + scroll.adjustedContentInset.bottom - scroll.bounds.height
            return end > 0 && abs(scroll.contentOffset.y - end) < 2 && !older && further
        })
        guard !fits else { return }
        let scroll = try #require(scrollView(in: controller.view))
        scroll.contentOffset.x = scroll.contentSize.width + scroll.adjustedContentInset.right - scroll.bounds.width
        let edge = CGPoint(x: scroll.bounds.midX, y: scroll.bounds.midY)
        #expect(PageSwipe.scrolls(scroll, at: edge, by: 1))
        #expect(!PageSwipe.scrolls(scroll, at: edge, by: -1))
    }

    private func scrollView(in view: UIView) -> UIScrollView? {
        if let scroll = view as? UIScrollView { return scroll }
        for child in view.subviews {
            if let found = scrollView(in: child) { return found }
        }
        return nil
    }
}
