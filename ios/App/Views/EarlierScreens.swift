import SwiftUI
import UIKit

/// Recent full-screen output is a read-only surface. Zoom here never changes the pty or the stored font size.
struct EarlierScreens: View {
    let terminal: VTerminal
    let screens: [[String]]
    let fits: Bool
    let switchPane: ((_ step: Int) -> Void)?
    let paneBefore: Bool
    @State private var zoom: CGFloat?
    @GestureState private var scale: CGFloat = 1

    var body: some View {
        let colors = terminal.defaultColors()
        let ink = terminal.readable ? ContrastFloor.raise(colors.foreground, on: colors.background) : colors.foreground
        GeometryReader { proxy in
            let margin = TerminalHost.margin
            let area = CGSize(width: proxy.size.width - 2 * margin, height: proxy.size.height)
            let fit = TerminalGrid.fitSize(cols: terminal.cols, rows: terminal.rows, in: area,
                                           range: 2...TerminalFontSize.range.upperBound, cell: TerminalCanvas.cell(size:))
            let stored = TerminalFontSize.stored(in: .standard)
            let initial = zoom ?? (fits ? fit : stored)
            let least = min(stored, fit)
            ScrollView([.horizontal, .vertical]) {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(screens.indices, id: \.self) { index in
                        if index > 0 { Divider() }
                        ScreenText(lines: screens[index])
                    }
                }
                .fixedSize()
                .padding(.horizontal, margin)
                .background(SideSwipe(switchPane: switchPane, paneBefore: paneBefore))
            }
            .defaultScrollAnchor(.bottomLeading)
            .font(.system(size: clamped(initial * scale, least: least), design: .monospaced))
            .simultaneousGesture(MagnifyGesture()
                .updating($scale) { value, scale, _ in scale = value.magnification }
                .onEnded { zoom = clamped(initial * $0.magnification, least: least) })
            .textSelection(.enabled)
            .foregroundStyle(Color(TerminalCanvas.color(ink)))
            .background(Color(TerminalCanvas.color(colors.background)))
            .accessibilityIdentifier("pane-earlier-screens")
        }
    }

    private func clamped(_ size: CGFloat, least: CGFloat) -> CGFloat {
        min(max(least, size), TerminalFontSize.range.upperBound)
    }
}

struct ScreenText: View {
    let lines: [String]

    var body: some View {
        Text(verbatim: lines.joined(separator: "\n")).fixedSize()
    }
}

/// SideSwipe gives the scroll view around it the split swipe pages have. SwiftUI's own drag can lose to iOS's Back.
private struct SideSwipe: UIViewRepresentable {
    let switchPane: ((Int) -> Void)?
    let paneBefore: Bool

    func makeCoordinator() -> PageSwipe {
        let swipe = PageSwipe { view, x in view.layer.sublayerTransform = CATransform3DMakeTranslation(x, 0, 0) }
        swipe.keepsBack = true
        return swipe
    }

    func makeUIView(context: Context) -> Probe { Probe(swipe: context.coordinator) }

    func updateUIView(_ view: Probe, context: Context) {
        context.coordinator.switchPane = switchPane
        context.coordinator.paneBefore = paneBefore
    }

    static func dismantleUIView(_ view: Probe, coordinator: PageSwipe) {
        if let scroll = view.scroll { coordinator.detach(from: scroll) }
    }

    /// Probe finds the scroll view once it is in a window.
    final class Probe: UIView {
        private let swipe: PageSwipe
        private(set) weak var scroll: UIScrollView?

        init(swipe: PageSwipe) {
            self.swipe = swipe
            super.init(frame: .zero)
            isUserInteractionEnabled = false
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { nil }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            guard window != nil, scroll == nil else { return }
            var next = superview
            while let view = next, !(view is UIScrollView) { next = view.superview }
            guard let found = next as? UIScrollView else { return }
            scroll = found
            swipe.attach(to: found)
        }
    }
}
