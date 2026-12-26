import SwiftUI
import UIKit

/// EarlierScreens covers a disconnected full-screen program with the last screens it showed, the newest at the bottom.
/// Reading once keeps the same text through a rotation.
struct EarlierScreens: View {
    let terminal: VTerminal
    let switchPane: ((_ step: Int) -> Void)?
    /// paneBefore is whether the split has a pane to the left.
    let paneBefore: Bool
    @State private var screens: [String] = []
    @State private var foreground = Color.primary
    @State private var background = Color.clear

    var body: some View {
        GeometryReader { proxy in
            if !screens.isEmpty {
                ScrollView {
                    VStack(alignment: .leading, spacing: 8) {
                        ForEach(screens.indices, id: \.self) { index in
                            if index > 0 { Rectangle().fill(foreground.opacity(0.4)).frame(height: 1) }
                            Text(verbatim: screens[index]).frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                    // the terminal's own margins, so a row as wide as its grid does not wrap
                    .padding(.leading, max(0, TerminalHost.margin - proxy.safeAreaInsets.leading))
                    .padding(.trailing, max(0, TerminalHost.margin - proxy.safeAreaInsets.trailing))
                    .background(SideSwipe(switchPane: switchPane, paneBefore: paneBefore))
                }
                .defaultScrollAnchor(.bottom)
                .font(.system(size: TerminalFontSize.stored(in: .standard), design: .monospaced))
                .textSelection(.enabled)
                .foregroundStyle(foreground)
                .background(background)
                .accessibilityIdentifier("pane-earlier-screens")
            }
        }
        .onAppear(perform: read)
    }

    private func read() {
        guard terminal.alternateScreen else { return }
        let frame = terminal.frame()
        let ink = frame.readable ? ContrastFloor.raise(frame.foreground, on: frame.background) : frame.foreground
        foreground = Color(TerminalCanvas.color(ink))
        background = Color(TerminalCanvas.color(frame.background))
        screens = terminal.seen.ending(with: frame).map { $0.joined(separator: "\n") }
    }
}

/// SideSwipe gives the scroll view around it the split swipe pages have. SwiftUI's own drag can lose to iOS's Back.
private struct SideSwipe: UIViewRepresentable {
    let switchPane: ((Int) -> Void)?
    let paneBefore: Bool

    func makeCoordinator() -> PageSwipe {
        PageSwipe { view, x in view.layer.sublayerTransform = CATransform3DMakeTranslation(x, 0, 0) }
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
