#if MADEGOOD_VOYAGES
    import Foundation

    /// Where charts come from: NOAA, or the synthetic charts of the Debug demo.
    protocol ChartNetwork: Sendable {
        /// NOAA's list of every region. `wifiOnly` keeps it off cellular and Low Data Mode.
        func catalog(wifiOnly: Bool) async throws -> Data
        /// Downloads the region's MBTiles file to a temporary file the caller then owns.
        func download(_ region: ChartRegion, progress: @escaping @Sendable (Double) -> Void) async throws -> URL
    }

    enum ChartNetworkError: Error, Equatable {
        case http(Int)
    }

    /// Straight to NOAA (docs/voyage-navigation.md, "Privacy"): NOAA sees the iPhone's IP
    /// address and which region it downloads. Ephemeral sessions: no cookies or cache, and
    /// nothing beyond what URLSession always sends.
    struct NOAAChartNetwork: ChartNetwork {
        func catalog(wifiOnly: Bool) async throws -> Data {
            let configuration = Self.configuration()
            if wifiOnly {
                configuration.allowsExpensiveNetworkAccess = false
                configuration.allowsConstrainedNetworkAccess = false
            }
            let session = URLSession(configuration: configuration)
            defer { session.finishTasksAndInvalidate() }
            let (data, response) = try await session.data(from: NOAAChartCatalog.url)
            try Self.check(response)
            return data
        }

        func download(_ region: ChartRegion, progress: @escaping @Sendable (Double) -> Void) async throws -> URL {
            let session = URLSession(configuration: Self.configuration())
            defer { session.finishTasksAndInvalidate() }
            let delegate = ProgressDelegate(progress)
            let (file, response) = try await session.download(from: region.downloadURL, delegate: delegate)
            do {
                try Self.check(response)
            } catch {
                try? FileManager.default.removeItem(at: file)
                throw error
            }
            return file
        }

        private static func configuration() -> URLSessionConfiguration {
            let configuration = URLSessionConfiguration.ephemeral
            configuration.urlCache = nil
            configuration.httpShouldSetCookies = false
            configuration.httpCookieAcceptPolicy = .never
            configuration.timeoutIntervalForRequest = 60
            return configuration
        }

        private static func check(_ response: URLResponse) throws {
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            guard status == 200 else { throw ChartNetworkError.http(status) }
        }

        /// Reports a download's progress from its task's `Progress`.
        private final class ProgressDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
            private let report: @Sendable (Double) -> Void
            private var observation: NSKeyValueObservation?

            init(_ report: @escaping @Sendable (Double) -> Void) {
                self.report = report
            }

            func urlSession(_ session: URLSession, didCreateTask task: URLSessionTask) {
                observation = task.progress.observe(\.fractionCompleted) { [report] progress, _ in
                    report(progress.fractionCompleted)
                }
            }
        }
    }
#endif
