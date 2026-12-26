@testable import SideA
import SideACore
import Testing

@MainActor @Test(arguments: [
    (DependencyState.missing, true), (.incompatible, true),
    // Nothing is said before Python has been looked for, or the menu would open on it at every launch.
    (.checking, false), (.ready, false),
]) func theMenuAsksForPythonOnlyWhenItIsKnownToBeMissing(state: DependencyState, asks: Bool) {
    let store = AccountStore.forTest()
    store.dependencies.python = Dependency(name: "Python", state: state)
    #expect(store.needsPython == asks)
}
