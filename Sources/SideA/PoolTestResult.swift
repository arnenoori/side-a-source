enum PoolTestResult: Equatable {
    case ready
    case failed(String)

    var label: String {
        switch self {
        case .ready: "Ready"
        case .failed(let message): message
        }
    }

    var isReady: Bool { self == .ready }
}
