import StudioCore

extension StudioLighting {
    private var offlineLEDLYD: [LEDLYDController] {
        ledlyd.lamps.filter { $0.phase == .idle && ledlyd.isSaved($0) }
    }

    var offlineSavedLightCount: Int { offlineLEDLYD.count + offlineWLED.count }

    var canReconnectSavedLights: Bool {
        !demo && !reconnectingSavedLights && canEditProfiles &&
        ((ledlyd.storageProblem == nil && !offlineLEDLYD.isEmpty) ||
         (wledStorageProblem == nil && !offlineWLED.isEmpty))
    }

    /// Only try the offline devices present at the click. Use the same saved-list
    /// and identity checks as each row, with no scanning or settings changes.
    func reconnectSavedLights() async {
        guard canReconnectSavedLights else { return }
        let lamps = offlineLEDLYD, controllers = offlineWLED
        let total = lamps.count + controllers.count
        let profile = activeProfile
        reconnectingSavedLights = true
        defer { reconnectingSavedLights = false }

        func canContinue() -> Bool {
            !Task.isCancelled && canEditProfiles && activeProfile == profile
        }

        for (index, lamp) in lamps.enumerated() {
            guard canContinue() else { break }
            guard lamp.phase == .idle, ledlyd.storageProblem == nil else { continue }
            status = "Connecting \(lampName(lamp)) (\(index + 1) of \(total))…"
            ledlyd.reconnect(lamp)
            await lamp.waitForReconnect()
        }
        // Lamp errors stay visible on their rows. Preserve the first WLED error
        // here because a later successful connection replaces its status.
        var problem: String?
        for (index, item) in controllers.enumerated() {
            guard canContinue() else { break }
            guard offlineWLED.contains(item), wledStorageProblem == nil else { continue }
            status = "Connecting \(item.label) (\(lamps.count + index + 1) of \(total))…"
            await reconnectWLED(item)
            if offlineWLED.contains(item), problem == nil { problem = "\(item.label) · \(status)" }
        }

        let connected = lamps.filter { $0.reading != nil }.count +
            controllers.filter { item in wled.contains { $0.identity == item.id } }.count
        if !canContinue() {
            status = "Reconnection stopped. \(connected) of \(total) connected. Check Lights before retrying."
        } else if connected == total {
            status = total == 1 ? "Light reconnected." : "Reconnected \(total) lights."
        } else {
            status = "Reconnected \(connected) of \(total). " +
                (problem ?? "Check power and disconnect any other controller before trying again.")
        }
    }
}
