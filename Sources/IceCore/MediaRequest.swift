import Foundation

public enum MediaAction: Equatable, Sendable {
    case toggle, next, previous, seek(Double)
}

/// Preserve the line-delimited JSON protocol used by the helper.
public enum MediaRequest: Codable, Equatable, Sendable {
    case refresh
    case control(id: String, action: MediaAction)

    private enum Key: CodingKey { case action, id, position }
    private enum Name: String, Codable { case refresh, toggle, next, previous, seek }

    public init(from decoder: Decoder) throws {
        let input = try decoder.container(keyedBy: Key.self)
        let name = try input.decode(Name.self, forKey: .action)
        let action: MediaAction
        switch name {
        case .refresh: self = .refresh; return
        case .toggle: action = .toggle
        case .next: action = .next
        case .previous: action = .previous
        case .seek:
            let position = try input.decode(Double.self, forKey: .position)
            guard position.isFinite, position >= 0 else { throw MediaServiceError.invalidRequest }
            action = .seek(position)
        }
        let id = try input.decode(String.self, forKey: .id)
        guard !id.isEmpty else { throw MediaServiceError.invalidRequest }
        self = .control(id: id, action: action)
    }

    public func encode(to encoder: Encoder) throws {
        var output = encoder.container(keyedBy: Key.self)
        guard case let .control(id, action) = self else {
            try output.encode(Name.refresh, forKey: .action)
            return
        }
        guard !id.isEmpty else { throw MediaServiceError.invalidRequest }
        try output.encode(id, forKey: .id)
        switch action {
        case .toggle: try output.encode(Name.toggle, forKey: .action)
        case .next: try output.encode(Name.next, forKey: .action)
        case .previous: try output.encode(Name.previous, forKey: .action)
        case .seek(let position):
            guard position.isFinite, position >= 0 else { throw MediaServiceError.invalidRequest }
            try output.encode(Name.seek, forKey: .action)
            try output.encode(position, forKey: .position)
        }
    }
}
