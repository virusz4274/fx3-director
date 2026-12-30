/// A provider-scoped physical identity. Display names and addresses can change.
public struct DeviceID: RawRepresentable, Hashable, Codable, Sendable {
    public let rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }
    public init(_ rawValue: String) { self.init(rawValue: rawValue) }
}

public struct SessionID: Hashable, Sendable {
    public let device: DeviceID
    public let generation: UInt64
    public init(device: DeviceID, generation: UInt64) {
        self.device = device
        self.generation = generation
    }
}

public struct EndpointID: Hashable, Codable, Sendable {
    public let device: DeviceID
    public let channel: String
    public init(device: DeviceID, channel: String = "main") {
        self.device = device
        self.channel = channel
    }
}
