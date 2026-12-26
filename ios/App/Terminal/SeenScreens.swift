import CoreGraphics
import Foundation

/// SeenScreens is the text of the last screens a full-screen program showed on this phone, kept in memory with their
/// terminal to be read while the connection is down.
struct SeenScreens {
    static let limit = 12
    static let byteLimit = 256 << 10
    /// interval is the least time between two frames turned into text, since a program can draw at the display's rate.
    static let interval: TimeInterval = 0.25
    private(set) var screens: [[String]] = []
    private var pending: Drawn?
    private var checked = -TimeInterval.infinity

    var isEmpty: Bool { screens.isEmpty && pending?.lines.isEmpty != false }

    /// note takes a drawn frame. The one it replaces is kept, so a screen that stood still is not lost to the interval.
    mutating func note(_ frame: VTFrame, at now: TimeInterval) {
        if let pending, now - checked >= Self.interval {
            checked = now
            add(pending.lines)
        }
        pending = Drawn(frame)
    }

    /// ending is the kept screens, oldest first, with `frame` as the newest.
    func ending(with frame: VTFrame?) -> [[String]] {
        var all = self
        if let pending { all.add(pending.lines) }
        if let frame { all.add(Drawn(frame).lines) }
        return all.screens
    }

    mutating func close(with frame: VTFrame?) {
        screens = ending(with: frame)
        pending = nil
    }

    private mutating func add(_ lines: [String]) {
        guard !lines.isEmpty, lines.reduce(0, { $0 + $1.utf8.count }) <= Self.byteLimit else { return }
        if let last = screens.last, replaces(last, with: lines) { screens.removeLast() }
        screens.append(lines)
        while screens.count > Self.limit || bytes > Self.byteLimit { screens.removeFirst() }
    }

    private var bytes: Int { screens.joined().reduce(0) { $0 + $1.utf8.count } }

    /// Ignore up to three counters changing in place. A scrolled line or a new message deserves its own screen.
    private func replaces(_ last: [String], with lines: [String]) -> Bool {
        let old = Set(last), new = Set(lines), before = Set(screens.dropLast().last ?? [])
        let filled = last.indices.filter { !last[$0].isEmpty }
        let lost = filled.filter { !new.contains(last[$0]) && !before.contains(last[$0]) }
        guard !lost.isEmpty else { return true }
        let kept = filled.filter { new.contains(last[$0]) }
        return lost.count <= 3 && kept.count * 2 >= filled.count
            && lost.allSatisfy { index in
                guard lines.indices.contains(index), !lines[index].isEmpty, !old.contains(lines[index]) else { return false }
                return last[index].split(whereSeparator: \.isNumber) == lines[index].split(whereSeparator: \.isNumber)
            }
    }

    /// Drawn is a frame without its images, whose pixels it must not keep alive.
    private struct Drawn {
        private var frame: VTFrame
        /// covers are the images drawn over text, in cells.
        private let covers: [CGRect]

        init(_ frame: VTFrame) {
            covers = frame.images.filter { $0.layer == .aboveText }.map(\.rect)
            self.frame = frame
            self.frame.images = []
            self.frame.above = nil
            self.frame.below = nil
            self.frame.ids = []
        }

        /// lines is the text that could be seen, each hidden cell a space so columns stay in place.
        var lines: [String] {
            var lines = frame.cells.enumerated().map { line($0.element, at: $0.offset) }
            while lines.last?.isEmpty == true { lines.removeLast() }
            return lines
        }

        private func line(_ cells: [VTCell], at y: Int) -> String {
            var text = ""
            for (x, cell) in cells.enumerated() where !cell.spacer && !cell.filler {
                let width = cell.wide ? 2 : 1
                let hidden = cell.text.isEmpty || TerminalCanvas.hides(cell, in: frame) || covers.contains {
                    $0.intersects(CGRect(x: x, y: y, width: width, height: 1).insetBy(dx: 0.01, dy: 0.01))
                }
                text += hidden ? String(repeating: " ", count: width) : cell.text
            }
            while text.last == " " { text.removeLast() }
            return text
        }
    }
}
