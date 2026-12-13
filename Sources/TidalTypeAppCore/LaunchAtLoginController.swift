import Foundation
import ServiceManagement

public enum LaunchAtLoginStatus: Equatable, Sendable {
    case notRegistered
    case enabled
    case requiresApproval
    case notFound
    case unavailable

    public var isEnabled: Bool {
        self == .enabled || self == .requiresApproval
    }

    public var displayText: String {
        switch self {
        case .notRegistered:
            return "Off"
        case .enabled:
            return "Enabled"
        case .requiresApproval:
            return "Requires approval in System Settings > Login Items"
        case .notFound:
            return "Unavailable in unbundled build"
        case .unavailable:
            return "Unavailable"
        }
    }
}

public protocol LaunchAtLoginControlling: Sendable {
    var status: LaunchAtLoginStatus { get }
    func setEnabled(_ enabled: Bool) throws
}

public extension LaunchAtLoginControlling {
    var isEnabled: Bool {
        status.isEnabled
    }
}

public struct SMAppServiceLaunchAtLoginController: LaunchAtLoginControlling {
    public init() {}

    public var status: LaunchAtLoginStatus {
        switch SMAppService.mainApp.status {
        case .notRegistered:
            return .notRegistered
        case .enabled:
            return .enabled
        case .requiresApproval:
            return .requiresApproval
        case .notFound:
            return .notFound
        @unknown default:
            return .unavailable
        }
    }

    public func setEnabled(_ enabled: Bool) throws {
        if enabled {
            try SMAppService.mainApp.register()
        } else {
            try SMAppService.mainApp.unregister()
        }
    }
}
