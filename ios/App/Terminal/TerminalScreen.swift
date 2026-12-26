import agtermCore
import Foundation
import Observation
import UIKit

/// TerminalScreen is what one pane view shows and sends: its terminal and the input that writes to it. Each attach starts
/// with a snapshot, so it gets a fresh terminal, which replaces the shown one only once it has something to show.
@MainActor
@Observable
final class TerminalScreen {
    private(set) var terminal: VTerminal
    /// open is whether typed input reaches the pane.
    private(set) var open = false
    @ObservationIgnored let input: TerminalInput
    /// redraw is the view's, told when what the canvas draws may have changed.
    @ObservationIgnored var redraw: () -> Void = {}
    /// onInput is the view's, told before each typed write and each paste attempt.
    @ObservationIgnored var onInput: () -> Void = {}
    /// onClose is the view's, told as input closes.
    @ObservationIgnored var onClose: () -> Void = {}
    /// replies gets the terminal's own answers to queries; nil answers nothing. Kept apart from typed input: the pane's
    /// current leader answers even while the keyboard is closed.
    @ObservationIgnored var replies: ((Data) -> Void)? {
        didSet { (incoming ?? terminal).onReply = replies }
    }
    /// appearance is the host's terminal look, kept across attaches; nil or `.empty` leaves the phone's own.
    @ObservationIgnored var appearance: PresentationAppearance? {
        didSet {
            guard appearance != oldValue else { return }
            restyle()
            redraw()
        }
    }
    @ObservationIgnored var systemDark = true {
        didSet {
            guard systemDark != oldValue else { return }
            restyle()
            redraw()
        }
    }
    private(set) var look = PresentationAppearance.empty
    /// hostDark is whether the host's look is dark, nil while the terminal draws the phone's own; the pane follows it.
    private(set) var hostDark: Bool?
    /// restyled is the pane's, told after every change of `look` so its pages take it too.
    @ObservationIgnored var restyled: () -> Void = {}
    /// settle is how long the history must stay still before a hold ends; agy pauses 150 ms between a resize and its reprint.
    static let settle: TimeInterval = 0.3
    static let holdLimit: TimeInterval = 2
    /// Hold is what the canvas draws while a host or program prints a conversation again.
    private enum Hold {
        case blank
        /// still is the text refitted to a new size before the program answered the resize.
        case still(VTFrame)
    }
    @ObservationIgnored private var hold: Hold?
    /// opening is whether a new attach is held.
    private(set) var opening = false
    /// incoming takes a new attach's output while `terminal` still shows the last one's.
    private var incoming: VTerminal?
    var awaitingSnapshot: Bool { incoming != nil }
    /// reported is whether the incoming attach's role is known.
    @ObservationIgnored private var reported = false
    /// previous is what `terminal` replaced, kept until the new one has shown some text.
    @ObservationIgnored private var previous: VTerminal?
    @ObservationIgnored private var fedSinceStill = false
    @ObservationIgnored private var settling: Task<Void, Never>?
    @ObservationIgnored private var limit: Task<Void, Never>?
    @ObservationIgnored var sleep: RemoteCatalogClient.Sleep = { try? await Task.sleep(for: .seconds($0)) }
    /// titles gets every title the stream sets, in parse order.
    @ObservationIgnored var titles: ((String) -> Void)? {
        didSet { (incoming ?? terminal).onTitle = titles }
    }

    init(cols: Int = 80, rows: Int = 24) {
        let terminal = VTerminal(cols: cols, rows: rows)
        self.terminal = terminal
        var current: () -> VTerminal? = { nil }
        input = TerminalInput { current() }
        current = { [weak self] in self?.terminal }
        restyle()
    }

    private func restyle() {
        let host = appearance.flatMap { $0 == .empty ? nil : $0 }
        let next = host ?? .phone(dark: systemDark)
        for styled in [terminal, incoming, previous].compactMap({ $0 }) {
            styled.apply(next)
            // programs choose colors for the Mac's background, so they need raising only where the phone brings its own
            styled.readable = host == nil
        }
        // from the host's own background: the terminal's reflects a program's OSC 11 too
        hostDark = host.map { UIColor(agtermHex: $0.background ?? "")?.isDark ?? true }
        guard next != look else { return }
        look = next
        restyled()
    }

    /// reset starts a fresh terminal at the attach's grid, keeping the callbacks.
    func reset(cols: Int, rows: Int) {
        incoming = nil
        previous = nil
        terminal = VTerminal(cols: cols, rows: rows)
        restyle()
        terminal.onReply = replies
        terminal.onTitle = titles
        cover()
    }

    private func cover() {
        release()
        hold = .blank
        opening = true
        redraw()
    }

    /// prepare starts a new attach's terminal behind the text already shown, which stays readable until the host answers.
    func prepare(cols: Int, rows: Int) {
        guard !terminal.isBlank || !terminal.seen.isEmpty else { return reset(cols: cols, rows: rows) }
        release()
        let next = VTerminal(cols: cols, rows: rows)
        incoming = next
        reported = false
        restyle()
        next.onReply = replies
        next.onTitle = titles
    }

    /// adopt shows the incoming terminal, if there is one.
    func adopt() {
        guard let next = incoming else { return }
        if next.alternateScreen || next.isBlank {
            next.seen = terminal.alternateScreen ? terminal.recentScreens : terminal.seen
        }
        previous = terminal
        terminal = next
        incoming = nil
        cover()
        settleLater()
    }

    /// abandon follows the attach's end: one that never got to show its text gives the screen back to the last one.
    func abandon() {
        incoming = nil
        guard let last = previous else { return }
        previous = nil
        // Two full-screen attaches already share their history, including any last frame ahead of the draw.
        if !last.alternateScreen || !terminal.alternateScreen { terminal = last }
        release()
        redraw()
    }

    func resize(cols: Int, rows: Int) {
        if let incoming {
            incoming.resize(cols: cols, rows: rows)
            return refit(cols: cols, rows: rows)
        }
        terminal.resize(cols: cols, rows: rows)
        holdStill()
        redraw()
    }

    /// refit fits text no attach is updating to the view. A full-screen program's rows stay, since only it can redraw them.
    func refit(cols: Int, rows: Int) {
        guard !terminal.alternateScreen, terminal.cols != cols || terminal.rows != rows else { return }
        terminal.resize(cols: cols, rows: rows)
        release()
        redraw()
    }

    enum Visibility { case waiting, visible, obscured }
    @ObservationIgnored var visibility: () -> Visibility = { .visible }
    @ObservationIgnored var covered: () -> Bool = { false }
    private var obscured: Bool { covered() || visibility() == .obscured }

    private func write(_ data: Data, to target: VTerminal) {
        // A role inside the block can lift a card after hidden text or reopen a page before it.
        let wasObscured = obscured
        if wasObscured, !target.outputCovered, target.alternateScreen { target.seen = target.recentScreens }
        target.feed(data)
        if target.alternateScreen, wasObscured || obscured { target.outputCovered = true }
    }

    func feed(_ data: Data) {
        if let next = incoming {
            write(data, to: next)
            // bytes before the role report only clear the screen
            if incoming === next, reported, !next.isBlank { adopt() }
            return
        }
        let rows = terminal.totalRows
        write(data, to: terminal)
        // Control bytes on a quiet attach's initial primary screen can clear its copy before the alternate screen arrives.
        if let previous, previous.alternateScreen, terminal.alternateScreen, terminal.seen.isEmpty {
            terminal.seen = previous.recentScreens
        }
        fedSinceStill = true
        guard let hold else { return redraw() }
        if case .still = hold, terminal.alternateScreen { return release() }
        if limit == nil { limit = releaseAfter(Self.holdLimit) }
        // a program's answer to a resize is a round trip away, so the wait starts at the first output after it
        if case .still = hold, settling == nil { return settleLater() }
        if terminal.totalRows != rows { settleLater() }
    }

    /// attached starts the wait of a new attach at the host's role report: bytes that come before it say nothing of the
    /// snapshot, which can be late.
    func attached() {
        if incoming != nil {
            reported = true
        } else if opening {
            settleLater()
        }
    }

    var held: VTFrame? {
        switch hold {
        case nil: return nil
        case .still(let frame): return frame
        case .blank:
            let colors = terminal.defaultColors()
            return VTFrame(cols: terminal.cols, rows: terminal.rows, cells: Array(repeating: [], count: terminal.rows), wraps: [],
                           foreground: colors.foreground, background: colors.background)
        }
    }

    private func holdStill() {
        switch hold {
        case .blank where settling == nil: return
        case .blank: return settleLater()
        // nothing scrolls on the alternate screen, and its text is cut wrong until the program repaints
        case nil where terminal.alternateScreen: return
        // once output came, the terminal may be cleared or half printed, so the first picture stays
        case .still where fedSinceStill: break
        case nil, .still:
            hold = .still(terminal.frame())
            fedSinceStill = false
        }
        settling?.cancel()
        settling = nil
        if limit == nil { limit = releaseAfter(Self.holdLimit) }
    }

    private func settleLater() {
        settling?.cancel()
        settling = releaseAfter(Self.settle)
        if limit == nil { limit = releaseAfter(Self.holdLimit) }
    }

    private func releaseAfter(_ delay: TimeInterval) -> Task<Void, Never> {
        Task { [weak self, sleep] in
            await sleep(delay)
            guard !Task.isCancelled else { return }
            self?.release()
        }
    }

    func release() {
        settling?.cancel()
        limit?.cancel()
        (settling, limit) = (nil, nil)
        guard hold != nil else { return }
        hold = nil
        opening = false
        redraw()
    }

    /// openInput lets typed input reach `typed` and a drag the program takes reach `gesture`; only typing returns the
    /// viewport to the bottom. Until it opens, typing is dropped and a drag scrolls locally.
    func openInput(typed: @escaping (Data) -> Void, gesture: @escaping (Data) -> Void) {
        input.send = { [weak self] data in
            self?.onInput()
            self?.release()
            self?.terminal.scrollToBottom()
            self?.redraw()
            typed(data)
        }
        input.gesture = gesture
        open = true
        redraw()
    }

    @ObservationIgnored var now: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
    /// Only a new frame on the canvas lets us give up the previous attach's scrollback.
    func drew(_ frame: VTFrame, of terminal: VTerminal) {
        guard incoming == nil, terminal === self.terminal, visibility() == .visible, !covered() else { return }
        if previous != nil, frame.cells.joined().contains(where: { !$0.text.isEmpty }) { previous = nil }
        terminal.outputCovered = false
        if terminal.alternateScreen { terminal.seen.note(frame, at: now()) }
    }

    func closeInput() {
        input.send = nil
        input.gesture = nil
        open = false
        input.ctrlLatched = false
        onClose()
    }
}
