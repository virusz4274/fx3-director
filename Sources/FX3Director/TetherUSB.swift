import Foundation
import ImageCaptureCore

struct TetherError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

struct TetherReply {
    let data: Data
    let id: UInt32

    static func decode(_ data: Data, response: Data) throws -> Self {
        // A PTP response has a 12-byte header and at most five UInt32 parameters.
        guard (12...32).contains(response.count), response.count.isMultiple(of: 4) else {
            throw TetherError("Invalid USB response size.")
        }
        var reader = PTP.Reader(b: Array(response))
        guard reader.uint(4) == UInt64(response.count), reader.uint(2) == 3,
              let status = reader.uint(2), let id = reader.uint(4) else {
            throw TetherError("Invalid USB response header.")
        }
        guard status == 0x2001 else {
            throw TetherError(String(format: "The camera refused the request (0x%04X).", UInt16(status)))
        }
        // ImageCaptureCore can renumber transactions. Open Capture needs this ID to stop.
        return Self(data: data, id: UInt32(id))
    }
}

@MainActor protocol TetherTransport: AnyObject {
    func send(_ opcode: UInt16, _ params: [UInt32], out: Data?) async throws -> TetherReply
}

extension TetherTransport {
    func send(_ opcode: UInt16, _ params: [UInt32] = []) async throws -> TetherReply {
        try await send(opcode, params, out: nil)
    }
}

@MainActor protocol TetherConnection: TetherTransport {
    var localIdentity: String? { get }
    func open() async throws
    func close() async throws
}

extension TetherConnection {
    var localIdentity: String? { nil }
}

/// Keep local completion tokens separate from the transaction numbers on the wire.
struct TetherRequests {
    private var sequence: UInt32 = 0
    private var pending: UInt32?

    mutating func begin() throws -> UInt32 {
        guard pending == nil else { throw TetherError("A USB command is already in progress.") }
        sequence &+= 1
        pending = sequence
        return sequence
    }

    mutating func finish(_ token: UInt32) -> Bool {
        guard token == pending else { return false }
        pending = nil
        return true
    }
}

/// One local camera per session. Discovery begins only when the user connects.
/// The caller owns device-specific commands, including ending preview before closing.
@MainActor final class TetherUSB: NSObject, TetherConnection {
    private static weak var owner: TetherUSB?
    private let vendor: UInt16
    private let product: UInt16
    // Stopping and immediately restarting discovery can leave an attached
    // camera missing until it is unplugged. Keep the local device list alive
    // after first use, but always close the session and release its delegate.
    private static let discovery = ICDeviceBrowser()
    private var browser: ICDeviceBrowser { Self.discovery }
    private var camera: ICCameraDevice?
    var localIdentity: String? { camera?.uuidString }
    private var releaseUnconfirmed = false
    private var started = false
    private var opening: CheckedContinuation<Void, Error>?
    private var pending: CheckedContinuation<TetherReply, Error>?
    private var closing: CheckedContinuation<Void, Error>?
    private var requests = TetherRequests()
    private var timer: Task<Void, Never>?

    init(vendor: UInt16, product: UInt16) {
        self.vendor = vendor
        self.product = product
        super.init()
    }

    func open() async throws {
        try Task.checkCancellation()
        guard !started, Self.owner == nil else {
            throw TetherError("Close the current USB session before reconnecting.")
        }
        started = true
        Self.owner = self
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { wait in
                opening = wait
                armTimeout(6, "No matching camera responded. Check USB tethering mode and the cable.")
                browser.delegate = self
                if browser.isBrowsing {
                    selectCamera()
                    return
                }
                browser.browsedDeviceTypeMask = ICDeviceTypeMask(rawValue:
                    ICDeviceTypeMask.camera.rawValue | ICDeviceLocationTypeMask.local.rawValue)!
                browser.start()
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                guard let self, self.opening != nil else { return }
                self.end(CancellationError())
            }
        }
    }

    private func selectCamera() {
        guard opening != nil, camera == nil else { return }
        let matches = (browser.devices ?? []).compactMap { $0 as? ICCameraDevice }.filter {
            $0.usbVendorID == vendor && $0.usbProductID == product &&
            $0.capabilities.contains(ICDeviceCapability.cameraDeviceCanAcceptPTPCommands.rawValue)
        }
        guard let match = matches.first else { return }
        guard matches.count == 1 else {
            end(TetherError("More than one matching camera is connected. Leave only one connected."))
            return
        }
        guard !match.hasOpenSession else {
            end(TetherError("The camera is already in use. Close its other USB session first."))
            return
        }
        camera = match
        match.delegate = self
        let opened: @MainActor @Sendable (Bool) -> Void = { [weak self] success in
            guard let self, match === self.camera, let wait = self.opening else {
                // A timed-out open can succeed after its caller has gone away.
                if success, match.hasOpenSession, match.delegate == nil {
                    match.requestCloseSession(options: nil) { _ in }
                }
                return
            }
            guard success, match.hasOpenSession else {
                self.end(TetherError("Could not open the camera. Close other tethering apps and retry."))
                return
            }
            self.timer?.cancel()
            self.opening = nil
            wait.resume()
        }
        match.requestOpenSession(options: nil) { error in
            DispatchQueue.main.async { opened(error == nil) }
        }
    }

    func send(_ opcode: UInt16, _ params: [UInt32], out: Data?) async throws -> TetherReply {
        guard opening == nil, closing == nil, let camera, camera.hasOpenSession else {
            throw TetherError("The USB camera session is unavailable. Reconnect the camera.")
        }
        guard params.count <= 5 else { throw TetherError("Too many USB command parameters.") }
        let token = try requests.begin()
        let packet = PTP.command(opcode, params, tid: token)
        // Finish a dispatched command even when its caller cancels. The caller can then
        // use the real reply ID for cleanup, including stopping an in-flight preview.
        return try await withCheckedThrowingContinuation { wait in
            pending = wait
            armTimeout(3, "The camera stopped responding. Check USB and reconnect.")
            camera.requestSendPTPCommand(packet, outData: out) { [weak self] data, response, error in
                DispatchQueue.main.async {
                    guard let self, let wait = self.pending, self.requests.finish(token) else { return }
                    self.timer?.cancel()
                    self.pending = nil
                    if error != nil {
                        wait.resume(throwing: TetherError("USB communication failed. Check the camera connection."))
                    } else {
                        wait.resume(with: Result { try TetherReply.decode(data, response: response) })
                    }
                }
            }
        }
    }

    func close() async throws {
        guard !releaseUnconfirmed else { throw TetherError("USB closure was not confirmed.") }
        guard Self.owner === self else { return }
        guard closing == nil else { throw TetherError("The USB session is already closing.") }
        guard opening == nil, let camera, camera.hasOpenSession else {
            end(CancellationError())
            return
        }
        pending?.resume(throwing: CancellationError())
        pending = nil
        try await withCheckedThrowingContinuation { wait in
            closing = wait
            armTimeout(3, "Could not confirm that the USB session closed.")
            camera.requestCloseSession()
        }
    }

    private func armTimeout(_ seconds: Int, _ message: String) {
        timer?.cancel()
        timer = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: .seconds(seconds)) } catch { return }
            guard let self, !Task.isCancelled else { return }
            // Never queue a second PTP command behind an unresponsive one.
            if self.camera != nil && (self.pending != nil || self.closing != nil || self.opening != nil) {
                self.releaseUnconfirmed = true
            }
            if self.pending != nil, let camera = self.camera, camera.hasOpenSession {
                camera.requestCloseSession(options: nil) { _ in }
            }
            self.end(TetherError(message))
        }
    }

    private func end(_ error: Error) {
        timer?.cancel()
        camera?.delegate = nil
        camera = nil
        browser.delegate = nil
        if Self.owner === self { Self.owner = nil }
        opening?.resume(throwing: error)
        pending?.resume(throwing: error)
        closing?.resume(throwing: error)
        opening = nil
        pending = nil
        closing = nil
    }

    private func disconnected(_ device: ICDevice) {
        guard device === camera else { return }
        end(TetherError("Camera disconnected. Check its power and USB cable, then reconnect."))
    }
}

extension TetherUSB: @preconcurrency ICDeviceBrowserDelegate, @preconcurrency ICCameraDeviceDelegate {
    func deviceBrowser(_ browser: ICDeviceBrowser, didAdd d: ICDevice, moreComing: Bool) {
        if !moreComing { selectCamera() }
    }
    func deviceBrowserDidEnumerateLocalDevices(_ browser: ICDeviceBrowser) { selectCamera() }
    func deviceBrowser(_ browser: ICDeviceBrowser, didRemove d: ICDevice, moreGoing: Bool) { disconnected(d) }
    func didRemove(_ d: ICDevice) { disconnected(d) }
    func device(_ d: ICDevice, didOpenSessionWithError error: Error?) {} // Completion block handles opening.
    func device(_ d: ICDevice, didCloseSessionWithError error: Error?) {
        guard d === camera else { return }
        guard let wait = closing else { disconnected(d); return }
        closing = nil
        end(CancellationError())
        if error != nil { wait.resume(throwing: TetherError("Could not confirm USB session closure.")) }
        else { wait.resume() }
    }
    func deviceDidBecomeReady(withCompleteContentCatalog d: ICCameraDevice) {}
    func cameraDevice(_ c: ICCameraDevice, didAdd items: [ICCameraItem]) {}
    func cameraDevice(_ c: ICCameraDevice, didRemove items: [ICCameraItem]) {}
    func cameraDevice(_ c: ICCameraDevice, didReceiveThumbnail t: CGImage?, for i: ICCameraItem, error: Error?) {}
    func cameraDevice(_ c: ICCameraDevice, didReceiveMetadata m: [AnyHashable: Any]?, for i: ICCameraItem, error: Error?) {}
    func cameraDevice(_ c: ICCameraDevice, didRenameItems items: [ICCameraItem]) {}
    func cameraDeviceDidChangeCapability(_ c: ICCameraDevice) {}
    func cameraDevice(_ c: ICCameraDevice, didReceivePTPEvent e: Data) {}
    func cameraDeviceDidRemoveAccessRestriction(_ d: ICDevice) {}
    func cameraDeviceDidEnableAccessRestriction(_ d: ICDevice) {}
}
