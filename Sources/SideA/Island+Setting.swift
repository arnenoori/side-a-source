import Foundation

extension Island {
    /// The Dynamic Island switch changed, here or from another Mac. `visible` reads it each time, but the panel on screen
    /// and the ⌃⌥ keys follow only `changed()`: without it, off would leave the notch up, ignoring clicks, and its keys
    /// taken; on would leave what is waiting hidden until the next request.
    func settingChanged() { changed(); handBackUnseen() }

    /// Which ⌃⌥ keys are taken: none, the ones a finished session's row answers to, or a request's.
    enum KeySet { case none, ready, requests }
}
