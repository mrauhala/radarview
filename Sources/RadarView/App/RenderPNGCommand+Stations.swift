import Foundation
import RadarData
import RadarRender

extension RenderPNGCommand {
    /// `--stations [minutes]`: the station plots, the observations fetched here (the main thread waits) and the
    /// legend of each plan viewport printed.
    static func applyStationOptions(_ options: CommandLineOptions, model: ViewerModel) {
        guard let minutes = options.stationMinutes else { return }
        model.stations.toleranceMinutes = max(1, min(30, minutes))
        model.stations.shown = true
        let start = ContinuousClock.now
        if let request = model.stationRequest() {
            if let source = SurfaceObsSources.best(for: request.box), source.coverage(of: request.box).hasData {
                do {
                    let data = try HeadlessStations.fetch(source, request)
                    model.installStations(data, request: request, fetchedAt: Date())
                    print(String(format: "stations: %d stations in %@ (%.0f ms; tolerance %@)", data.series.count, "\(request.box)",
                                 start.duration(to: .now).milliseconds, StationPlanner.tolerance(model.stations.toleranceMinutes)))
                } catch {
                    printError("stations: \(error.localizedDescription)")
                    model.stations.status = .failed(error.localizedDescription)
                }
            } else {
                model.stations.status = .noCoverage("No station observations here")
                print("stations: no coverage for \(request.box)")
            }
        }
        for i in model.viewports.indices {
            if let layer = model.stationLayer(i) {
                print("stations \(viewportLetter(i)): \(layer.plots.count) after thinning · " + layer.legend.joined(separator: " · "))
            }
        }
    }
}

/// The observation fetch of `--render-png`: the main thread waits for it (the request runs on another thread).
enum HeadlessStations {
    nonisolated static func fetch(_ source: any SurfaceObsSource, _ request: LightningRequest, timeout: TimeInterval = 180) throws -> SurfaceObsData {
        final class Box: @unchecked Sendable { var result: Result<SurfaceObsData, any Error>? }
        let box = Box()
        let done = DispatchSemaphore(value: 0)
        Task.detached {
            do {
                box.result = .success(try await source.observations(in: .box(request.box), during: request.interval,
                                                                    parameters: StationPlanner.parameters, resolution: .native))
            } catch {
                box.result = .failure(error)
            }
            done.signal()
        }
        guard done.wait(timeout: .now() + timeout) == .success, let result = box.result else {
            throw ObservationDataError.invalidRequest("Station observation fetch timed out after \(Int(timeout)) s")
        }
        return try result.get()
    }
}
