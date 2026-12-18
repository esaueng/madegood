#if MADEGOOD_VOYAGES && DEBUG
    import Foundation
    import WaterKit

    /// Synthetic instruments for UI tests and screenshots (`-demoInstruments`): NMEA 0183
    /// every second at the fixtures' fake origin, without a network. Settings for the demo
    /// go to their own store, emptied at launch; `-demoInstrumentsOn` starts it connected.
    final class DemoInstrumentLink: InstrumentLink, @unchecked Sendable {
        nonisolated static var isRequested: Bool {
            ProcessInfo.processInfo.arguments.contains("-demoInstruments")
        }

        static func prepareIfRequested() {
            guard isRequested else { return }
            guard let defaults = UserDefaults(suiteName: "demo-instruments") else { return }
            defaults.removePersistentDomain(forName: "demo-instruments")
            if ProcessInfo.processInfo.arguments.contains("-demoInstrumentsOn") {
                InstrumentSource(kind: .nmeaTCP, host: "192.168.4.1", port: 10110).save(to: defaults)
                defaults.set(true, forKey: InstrumentSource.Key.enabled)
            }
        }

        private let queue = DispatchQueue(label: "app.madegood.instruments.demo")
        private let lock = NSLock()
        private var timer: DispatchSourceTimer?
        private var tick = 0

        func start(_ handler: @escaping @Sendable (InstrumentLinkEvent) -> Void) {
            let timer = DispatchSource.makeTimerSource(queue: queue)
            timer.schedule(deadline: .now() + 0.2, repeating: 1)
            timer.setEventHandler { [weak self] in
                guard let self else { return }
                let tick = self.lock.withLock {
                    defer { self.tick += 1 }
                    return self.tick
                }
                if tick == 0 { handler(.ready) }
                handler(.data(Data(Self.sentences(tick: tick).utf8), endsMessage: false))
            }
            lock.withLock { self.timer = timer }
            timer.resume()
        }

        func cancel() {
            lock.withLock {
                defer { timer = nil }
                return timer
            }?.cancel()
        }

        /// A second of a sailing boat's instruments, varying a little with `tick`.
        static func sentences(tick: Int) -> String {
            let wobble = Double(tick % 5)
            let bodies = [
                "IIMWV,\(String(format: "%.1f", 42 + wobble)),R,\(String(format: "%.1f", 12.4 + wobble / 10)),N,A",
                "IIMWV,\(String(format: "%.1f", 58 + wobble)),T,9.8,N,A",
                "IIDPT,\(String(format: "%.1f", 8.2 + wobble / 10)),0.5",
                "IIVHW,,T,,M,6.1,N,11.3,K",
                "IIHDT,\(String(format: "%.1f", 92 + wobble)),T",
                "GPRMC,120000.00,A,1000.0000,N,03000.0000,W,6.3,090.0,010100,0.0,E,A",
                "IIMTW,18.5,C",
                "IIRPM,E,0,1450,,A",
            ]
            return bodies.map { "$" + $0 + "*" + String(format: "%02X", NMEASentence.checksum($0)) + "\r\n" }.joined()
        }
    }
#endif
