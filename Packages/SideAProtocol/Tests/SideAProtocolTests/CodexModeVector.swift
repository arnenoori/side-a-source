import Foundation
import SideAProtocol

/// The shape of `CodexModeVector.*`: a Codex thread's settings as the app server reports them and as its rollout records
/// them, with the mode both name and whether a reply then takes Face ID. SideACore's `CodexModeVectorTests` and
/// `bridge/tests/test_remote.py` run the cases; here they only round-trip with the other fixtures.
struct CodexModeVector: Codable {
    struct Case: Codable {
        let name: String
        let appServer: VectorJSON
        let rollout: VectorJSON
        let mode: PermissionMode?
        let faceID: Bool
    }

    let cases: [Case]
}

/// Any JSON, written back as it was read.
indirect enum VectorJSON: Codable {
    case null, bool(Bool), number(Double), string(String), array([VectorJSON]), object([String: VectorJSON])

    init(from decoder: Decoder) throws {
        let value = try decoder.singleValueContainer()
        if value.decodeNil() { self = .null }
        else if let bool = try? value.decode(Bool.self) { self = .bool(bool) }
        else if let number = try? value.decode(Double.self) { self = .number(number) }
        else if let string = try? value.decode(String.self) { self = .string(string) }
        else if let array = try? value.decode([VectorJSON].self) { self = .array(array) }
        else { self = .object(try value.decode([String: VectorJSON].self)) }
    }

    func encode(to encoder: Encoder) throws {
        var value = encoder.singleValueContainer()
        switch self {
        case .null: try value.encodeNil()
        case .bool(let bool): try value.encode(bool)
        case .number(let number):
            if number.rounded() == number, abs(number) < 1e15 { try value.encode(Int(number)) } else { try value.encode(number) }
        case .string(let string): try value.encode(string)
        case .array(let array): try value.encode(array)
        case .object(let object): try value.encode(object)
        }
    }
}
