import SideAProtocol
import SideARemoteKit
import SideARemoteShared
import SwiftUI
import UIKit

extension CallSetupPurpose: Identifiable {
    var id: Self { self }
}

extension View {
    /// Setup over everything, for `purpose` while it is set: full screen on a phone, a form sheet on an iPad. `call` starts
    /// the call setup was opened for, once setup is gone, with no animation either way, so the voice's page gives way
    /// straight to the call's screen.
    func callSetup(_ purpose: Binding<CallSetupPurpose?>, model: AppModel, call: @escaping (SessionKey) -> Void = { _ in }) -> some View {
        modifier(CallSetupCover(purpose: purpose, model: model, call: call))
    }
}

private struct CallSetupCover: ViewModifier {
    @Binding var purpose: CallSetupPurpose?
    let model: AppModel
    var call: (SessionKey) -> Void
    @State private var calling: SessionKey?

    private static let sheet = UIDevice.current.userInterfaceIdiom == .pad

    func body(content: Content) -> some View {
        if Self.sheet {
            content.sheet(item: $purpose, onDismiss: startCall) { purpose in
                flow(purpose).presentationSizing(.form)
            }
        } else {
            content.fullScreenCover(item: $purpose, onDismiss: startCall) { purpose in flow(purpose) }
        }
    }

    private func flow(_ purpose: CallSetupPurpose) -> some View {
        CallSetupFlow(model: model, purpose: purpose) { startsCall in
            if startsCall, case .call(let session) = purpose {
                calling = session
                withTransaction(Self.instant) { self.purpose = nil }
            } else {
                self.purpose = nil
            }
        }
        .environment(model)
    }

    private func startCall() {
        guard let session = calling else { return }
        calling = nil
        withTransaction(Self.instant) { call(session) }
    }

    private static var instant: Transaction {
        var transaction = Transaction()
        transaction.disablesAnimations = true
        return transaction
    }
}

/// Setting calls up: the key if the Mac has none, in the system's appearance; then the voice, dark like the call it
/// leads to; then the call. Each step is skipped when the Mac already has what it asks for.
struct CallSetupFlow: View {
    let model: AppModel
    let purpose: CallSetupPurpose
    /// Closes setup; true to start the call it was opened for.
    var done: (Bool) -> Void
    @State private var samples: VoiceSamples
    @State private var entry: CallKeyEntry
    /// Where it opened, kept once known, so the key being taken pushes the voice rather than swapping the page under it.
    @State private var root: CallSetupStep?
    @State private var path: [CallSetupStep] = []
    @Environment(\.scenePhase) private var scenePhase

    init(model: AppModel, purpose: CallSetupPurpose, done: @escaping (Bool) -> Void) {
        self.model = model; self.purpose = purpose; self.done = done
        let store = model.callSetup
        let demo = store.backend is DemoCallSetup
        _samples = State(initialValue: VoiceSamples(store: store, cache: demo ? .demo : .shared, silent: demo))
        _entry = State(initialValue: demo ? DemoCallSetup.keyEntry : CallKeyEntry())
    }

    private var store: CallSetupStore { model.callSetup }

    /// The Mac answers now. Out of reach, a key waits for it and the settings are read again once it is back.
    private var reachable: Bool { !store.demoOffline && !model.mac.isOffline && !model.mac.isAway }

    var body: some View {
        NavigationStack(path: $path) {
            page(root)
                .navigationDestination(for: CallSetupStep.self) { page($0) }
        }
        .task {
            await store.refresh()
            settle()
        }
        .onChange(of: store.settings) { settle() }
        .onChange(of: reachable) { _, now in
            guard now else { return }
            Task {
                if root == nil { await store.refresh() }
                if await entry.macBack(store) { keyTaken() }
            }
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .background { entry.left() }
        }
        // An iPad's sheet can be swiped away without Close.
        .onDisappear {
            entry.left()
            samples.end()
        }
    }

    private func settle() {
        guard root == nil, let settings = store.settings else { return }
        let first = CallSetupStep.first(settings, for: purpose)
        root = first
        guard first == .call else { return }
        // Set up, but the button still read an older hello: read it again, or the call would find no calls on offer.
        Task {
            await store.backend.offersChanged()
            done(true)
        }
    }

    @ViewBuilder private func page(_ step: CallSetupStep?) -> some View {
        switch step {
        case .key?:
            CallKeyStep(store: store, entry: entry, mac: model.mac.name, reachable: reachable, taken: keyTaken, close: close)
        case .voice?:
            CallVoicePicker(store: store, purpose: purpose, samples: samples, finish: finish, close: close)
        case .call?:
            Color.black.ignoresSafeArea()
        case nil:
            CallSetupWaiting(loading: store.loading, waitingFor: reachable ? nil : model.mac.name) { Task { await store.refresh() } } close: { close() }
        }
    }

    private func close() {
        entry.left()
        samples.end()
        done(false)
    }

    private func keyTaken() {
        entry.left()
        if let next = CallSetupStep.afterKey(for: purpose) { path.append(next) } else { done(false) }
    }

    private func finish(_ voice: String) async throws {
        // The app's audio session goes back before anything else: the call's WebKit takes one of its own that won't mix.
        samples.end()
        if purpose.turnsOn {
            try await store.turnOn(voice: voice)
            guard model.tools.callEntry == .call || model.isDemo else { throw CallSetupFailure.notOffered(model.mac.name) }
            done(purpose.calls)
        } else {
            try await store.setVoice(voice)
            done(false)
        }
    }

    static func message(_ error: Error) -> String {
        switch error {
        case ToolError.cancelled: "Calls weren't turned on."
        default: MacTools.message(error)
        }
    }
}

enum CallSetupFailure: LocalizedError {
    /// The Mac took the change, but its hello still offers no calls.
    case notOffered(String)

    var errorDescription: String? {
        switch self {
        case .notOffered(let mac): "\(mac) didn't say calls are on. Try again."
        }
    }
}

/// Before the Mac has said what it has: a spinner; waiting, quietly, for a Mac out of reach, and trying again by itself
/// once it is back; or what the Mac said and a way to ask again.
private struct CallSetupWaiting: View {
    let loading: CallSetupStore.Loading
    let waitingFor: String?
    var retry: () -> Void
    var close: () -> Void

    var body: some View {
        ZStack {
            Color(.systemBackground).ignoresSafeArea()
            if let waitingFor {
                VStack(spacing: Space.s) {
                    ProgressView().tint(.secondary)
                    Text("Waiting for \(waitingFor)…").foregroundStyle(.secondary)
                }
                .accessibilityElement(children: .combine)
            } else if case .failed(let message) = loading {
                ContentUnavailableView {
                    Label(message, systemImage: "exclamationmark.triangle")
                } actions: {
                    Button("Try Again", action: retry)
                        .buttonStyle(.glass)
                        .controlSize(.large)
                }
            } else {
                ProgressView().controlSize(.large)
            }
        }
        .toolbarBackgroundVisibility(.hidden, for: .navigationBar)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("Close", systemImage: "xmark", action: close).tint(.primary)
            }
        }
    }
}
