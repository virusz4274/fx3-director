import Foundation
import Testing
import StudioCore

@Test func endpointIdentitySurvivesStorageAndReconnect() throws {
    let device = DeviceID("fixture:1")
    let endpoint = EndpointID(device: device, channel: "2")
    #expect(endpoint != EndpointID(device: device))
    let data = try JSONEncoder().encode(endpoint)
    #expect(try JSONDecoder().decode(EndpointID.self, from: data) == endpoint)
    #expect(SessionID(device: device, generation: 1) != SessionID(device: device, generation: 2))
}
