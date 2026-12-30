#if targetEnvironment(simulator)
    import Foundation
    #if DEBUG
        import MWDATMockDevice
    #endif

    extension Studio {
        var isDisplaySimulator: Bool {
            #if DEBUG
                return Bundle.main.bundleIdentifier == "app.codexdisplay.preview"
                    && ProcessInfo.processInfo.arguments.contains("--display-preview")
            #else
                return false
            #endif
        }

        #if DEBUG
            func showPreviewThreads(band: Bool = false) {
                guard isDisplaySimulator, glasses.connected, canBrowseThreads else { return }
                let samples = [
                    ("Pack for Sunday", "Bring a water bottle, a map and a rain jacket."),
                    ("Demo project", "The project marker is Aurora 42.")
                ]
                let rows = samples.map {
                    SavedThread(id: UUID(), title: $0.0, project: "Demo", updatedAt: Int(Date().timeIntervalSince1970))
                }
                previewThreads.start(rows, glasses: glasses, band: band) { id in
                    rows.firstIndex { $0.id == id }.map { samples[$0].1 }
                }
            }
        #endif

        /// Only dedicated simulator launchers can consume the one-time handoff.
        func openSimulatorDemo() async {
            let arguments = ProcessInfo.processInfo.arguments
            guard isDisplaySimulator || Bundle.main.bundleIdentifier == "app.codexdisplay.demo",
                arguments.contains("--simulator-demo"), arguments.contains("--mock-glasses")
            else { return }
            let address = isDisplaySimulator ? "http://127.0.0.1:18789" : "http://127.0.0.1:18788"
            let input = URL.documentsDirectory.appendingPathComponent(".simulatorPair")
            let result = URL.documentsDirectory.appendingPathComponent(".simulatorReady")
            let files = FileManager.default
            var ready = false
            defer {
                try? Data((ready ? "ready" : "failed").utf8).write(to: result, options: .withoutOverwriting)
            }
            do {
                let info = try files.attributesOfItem(atPath: input.path)
                guard info[.type] as? FileAttributeType == .typeRegular,
                    info[.posixPermissions] as? Int == 0o600, info[.size] as? Int == 8
                else {
                    throw ServiceError("Invalid demo handoff.")
                }
                let code = try String(contentsOf: input, encoding: .ascii)
                try files.removeItem(at: input)
                let details = try PairDetails(address, code: code)
                if let previous = desk.credential {
                    guard previous.endpoint == details.endpoint else {
                        alert = "Disconnect the Mac in this demo app before restarting the demo."
                        return
                    }
                    // Foregrounding may already have started a probe of the previous bridge.
                    for _ in 0..<100 where desk.checking { try await Task.sleep(for: .milliseconds(50)) }
                    try await desk.forget(localOnly: true)
                }
                finder.select(.glasses)
                try await desk.pair(address: address, code: details.code)
                for _ in 0..<120 where !glasses.connected { try await Task.sleep(for: .milliseconds(50)) }
                guard desk.connected, desk.project?.name == "Demo",
                    glasses.connected, glasses.mockDisplay != nil
                else {
                    throw ServiceError("The demo is unavailable.")
                }
                #if DEBUG
                    if isDisplaySimulator {
                        let portFile = files.temporaryDirectory.appendingPathComponent("mwdat_test_server_port.txt")
                        _ = try await MockDeviceKit.shared.startTestServer(port: 9000, portFilePath: portFile.path)
                        showPreviewThreads(band: arguments.contains("--preview-band"))
                        for _ in 0..<160 where previewThreads.drawing { try await Task.sleep(for: .milliseconds(50)) }
                        guard previewThreads.screen != nil, !previewThreads.drawing, glasses.displayActive else {
                            throw ServiceError("Preview unavailable.")
                        }
                    }
                #endif
                ready = true
            } catch {
                alert = isDisplaySimulator
                    ? "Could not start Display Preview. Check port 9000 and restart the glasses simulator."
                    : "Could not start the demo. Close its Terminal window and reopen Try in Simulator.command."
            }
        }
    }
#endif
