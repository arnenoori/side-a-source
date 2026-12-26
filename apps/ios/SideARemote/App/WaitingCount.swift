import SideAProtocol
import SwiftUI
import UIKit

extension EnvironmentValues {
    /// On a phone, what other sessions ask while one session's page is open (`WaitingCapsule.compact`).
    @Entry var waitingElsewhere: [RemoteRequest] = []
}

/// How many other sessions need you, as a badge on the page's own back button, the way Messages counts other conversations
/// there. Back is the list, where each one waiting shows what it asks and can be answered. The system button keeps its
/// swipe, its history menu and its size, and a badge takes no room from the title, where a back title gives way to a long
/// one. It sits on the bar over the button's corner, outside the button's glass, which would clip it and draw it in its own
/// tint; it comes once the page has, and goes as it leaves.
struct BackBadge: UIViewControllerRepresentable {
    let count: Int

    func makeUIViewController(context: Context) -> Pinner { Pinner() }

    func updateUIViewController(_ pinner: Pinner, context: Context) {
        pinner.waiting = count
        pinner.pin()
    }

    final class Pinner: UIViewController {
        var waiting = 0
        private weak var badge: UILabel?
        private weak var pinned: UIView?
        private weak var height: NSLayoutConstraint?
        private weak var width: NSLayoutConstraint?
        private var showing = false
        private var looking: Task<Void, Never>?

        nonisolated deinit {}

        override func viewDidAppear(_ animated: Bool) {
            super.viewDidAppear(animated)
            showing = true
            pin()
        }

        override func viewWillDisappear(_ animated: Bool) {
            super.viewWillDisappear(animated)
            // The bar may give the button to the next page's back.
            showing = false
            looking?.cancel()
            looking = nil
            unpin()
        }

        func pin() {
            guard showing, waiting > 0 else { return unpin() }
            if !attach() {
                unpin()
                look()
            }
        }

        private func attach() -> Bool {
            guard let bar = navigationController?.navigationBar, let back = Self.backButton(in: bar) else { return false }
            let label = badge ?? make()
            if label.superview !== bar || pinned !== back {
                label.removeFromSuperview()
                bar.addSubview(label)
                let height = label.heightAnchor.constraint(equalToConstant: Self.side)
                let width = label.widthAnchor.constraint(greaterThanOrEqualToConstant: Self.side)
                NSLayoutConstraint.activate([
                    label.centerYAnchor.constraint(equalTo: back.topAnchor, constant: 4),
                    label.centerXAnchor.constraint(equalTo: back.trailingAnchor, constant: -4),
                    height, width,
                ])
                (self.height, self.width) = (height, width)
                pinned = back
            }
            fit(label, to: bar.traitCollection)
            label.text = "\(waiting)"
            bar.bringSubviewToFront(label)
            back.accessibilityValue = waiting == 1 ? "1 other session needs you" : "\(waiting) other sessions need you"
            return true
        }

        private func unpin() {
            pinned?.accessibilityValue = nil
            badge?.removeFromSuperview()
        }

        /// A page opened straight from launch appears before the bar has made its back button.
        private func look() {
            guard looking == nil else { return }
            looking = Task { [weak self] in
                for _ in 0..<10 {
                    try? await Task.sleep(for: .milliseconds(200))
                    guard let self, !Task.isCancelled, self.showing, self.waiting > 0 else { return }
                    if self.attach() { break }
                }
                self?.looking = nil
            }
        }

        /// The badge at the default text size; it grows with the text size, up to `largest`, since the bar's own back
        /// button doesn't grow at all.
        private static let side: CGFloat = 18
        private static let largest: CGFloat = 17

        /// The count in the caption size the person reads at, the badge's round ends kept round.
        private func fit(_ label: UILabel, to traits: UITraitCollection) {
            let base = UIFont.monospacedDigitSystemFont(ofSize: 12, weight: .semibold)
            let font = UIFontMetrics(forTextStyle: .caption1).scaledFont(for: base, maximumPointSize: Self.largest, compatibleWith: traits)
            let side = max(Self.side, (font.lineHeight + 4).rounded())
            if label.font != font { label.font = font }
            if height?.constant != side {
                height?.constant = side
                width?.constant = side
                label.layer.cornerRadius = side / 2
            }
        }

        override func viewDidLoad() {
            super.viewDidLoad()
            registerForTraitChanges([UITraitPreferredContentSizeCategory.self]) { (self: Self, _) in self.pin() }
        }

        private func make() -> UILabel {
            let label = BadgeLabel()
            label.translatesAutoresizingMaskIntoConstraints = false
            label.font = .monospacedDigitSystemFont(ofSize: 12, weight: .semibold)
            label.textAlignment = .center
            label.textColor = .black
            label.backgroundColor = UIColor(Color.amberFill)
            label.layer.cornerRadius = Self.side / 2
            label.layer.masksToBounds = true
            label.isAccessibilityElement = false
            label.isUserInteractionEnabled = false
            badge = label
            return label
        }

        /// The page puts nothing at the bar's leading edge but the system's back button: the first control there of a button's
        /// size. (UIKit names it only while UI automation runs, so the name can't find it.)
        private static func backButton(in bar: UINavigationBar) -> UIView? {
            func find(_ view: UIView) -> UIView? {
                if view is UIControl, !view.isHidden, view.alpha > 0.01 {
                    let frame = view.convert(view.bounds, to: bar)
                    if frame.minX < bar.bounds.width / 4, frame.width >= 30, frame.width <= 100, frame.height >= 30 { return view }
                }
                for subview in view.subviews {
                    if let found = find(subview) { return found }
                }
                return nil
            }
            return find(bar)
        }
    }

    /// Room around a count of two digits.
    private final class BadgeLabel: UILabel {
        nonisolated deinit {}

        override var intrinsicContentSize: CGSize {
            let size = super.intrinsicContentSize
            return CGSize(width: size.width + 10, height: size.height)
        }
    }
}
