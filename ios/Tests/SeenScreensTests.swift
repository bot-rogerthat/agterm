import agtermCore
import SwiftUI
import Testing
import UIKit
@testable import agterm

@MainActor
struct SeenScreensTests {
    private static let clear = "\u{1b}[2J\u{1b}[H"

    private func read(_ terminal: VTerminal) -> [[String]] { terminal.seen.ending(with: terminal.frame()) }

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
        harness.attach.role("leader", 2)
        harness.attach.print("\u{1b}[?1049h\(Self.clear)C")
        #expect(read(screen.terminal) == [["A"], ["B"], ["C"]])

        let other = try #require(harness.pane.panes.last)
        await harness.pane.switchPane(to: other.identity)
        #expect(read(screen.terminal).isEmpty)
        withExtendedLifetime(host) {}
    }

    @Test func aBlankScreenOffersTheLastFrameButANewPaneDoesNot() {
        var seen = SeenScreens()
        let first = frame(["first", "line"])
        let blank = frame(["", ""])
        #expect(!seen.hasEarlier(than: first))
        seen.note(first, at: 0)
        #expect(!seen.hasEarlier(than: first))
        #expect(seen.hasEarlier(than: blank))
        #expect(seen.hasEarlier(than: frame(["next", "page"])))
    }

    @Test func aSilentAttachKeepsHistoryUntilTheFirstPrimaryOutput() {
        let screen = TerminalScreen(cols: 20, rows: 5)
        screen.feed(Data("\u{1b}[?1049hfirst".utf8))
        let original = screen.terminal
        original.seen.note(original.frame(), at: 0)
        screen.prepare(cols: 20, rows: 5)
        screen.attached()
        screen.adopt()
        #expect(screen.terminal !== original)
        #expect(read(screen.terminal) == [["first"]])
        screen.feed(Data("shell".utf8))
        #expect(screen.terminal.seen.isEmpty)
        #expect(read(screen.terminal) == [["shell"]])
    }

    @Test func theScreensOpenAtTheNewestAndTakeTheSplitSwipe() async throws {
        let terminal = VTerminal(cols: 20, rows: 40)
        terminal.feed(Data("\u{1b}[?1049h\(Self.clear)\((0..<40).map { "a \($0)" }.joined(separator: "\r\n"))".utf8))
        terminal.seen.note(terminal.frame(), at: 0)
        terminal.feed(Data("\(Self.clear)\((0..<40).map { "b \($0)" }.joined(separator: "\r\n"))".utf8))
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        let controller = UIHostingController(rootView: EarlierScreens(terminal: terminal, switchPane: { _ in }, paneBefore: true))
        window.rootViewController = controller
        window.isHidden = false
        defer { window.isHidden = true }

        #expect(await eventually(3) {
            guard let scroll = scrollView(in: controller.view), scroll.contentSize.height > scroll.bounds.height else { return false }
            let end = scroll.contentSize.height + scroll.adjustedContentInset.bottom - scroll.bounds.height
            return abs(scroll.contentOffset.y - end) < 2 && scroll.gestureRecognizers?.contains { $0.delegate is PageSwipe } == true
        })
    }

    private func scrollView(in view: UIView) -> UIScrollView? {
        if let scroll = view as? UIScrollView { return scroll }
        for child in view.subviews {
            if let found = scrollView(in: child) { return found }
        }
        return nil
    }
}
