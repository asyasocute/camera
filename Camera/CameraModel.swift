import AVFoundation
import Combine
import UIKit

/// Live camera values, polled ~7×/s. Separate from CameraModel so only the views showing them
/// re-render on every poll, not the whole camera screen.
@MainActor
final class LiveReadout: ObservableObject {
    @Published fileprivate(set) var value = Readout.zero
}

/// A zoom button: a back lens, or the main camera with a digital zoom (a crop of its raw frame).
struct ZoomStop: Identifiable, Hashable {
    let lens: Lens
    let digitalZoom: Double

    var id: String { "\(lens.id)@\(digitalZoom)" }
    var zoom: Double { lens.zoom * digitalZoom }
    var shortLabel: String { zoom.formatted(.number.precision(.fractionLength(0...1))) }
    var label: String { shortLabel + "×" }
}

@MainActor
final class CameraModel: ObservableObject {
    enum Phase: Equatable {
        case starting
        case running
        case denied
        case failed(String)
    }

    let service = CaptureService()
    private let darkroom = Darkroom()
    private let orientation = OrientationTracker()
    let gallery = GalleryStore()

    @Published private(set) var phase: Phase = .starting
    @Published private(set) var lenses: [Lens] = []
    @Published private(set) var state: LensState?
    /// Crop factor of the main camera's frame; 1 on other lenses.
    @Published private(set) var digitalZoom = 1.0
    let live = LiveReadout()
    let location = LocationProvider()
    private var readout: Readout { live.value }
    /// From the press until the sensor has taken the frame. The next shot can start right after, while
    /// this one is still on its way to disk.
    @Published private(set) var isExposing = false
    /// Shots not on disk yet. Capped so rapid tapping can't queue up shots the camera would take late.
    @Published private(set) var shotsInFlight = 0
    private static let maxShotsInFlight = 2
    private var shotNumber = 0
    @Published private(set) var developing = 0
    @Published private(set) var message: String?
    @Published private(set) var lastShot: ReviewShot?

    /// ISO and shutter switch to manual independently; one manual and one auto is a priority mode.
    /// Switching one to manual starts it from the current value.
    @Published var manualISO = false {
        didSet {
            guard manualISO != oldValue else { return }
            if manualISO { iso = readout.iso }
            applyExposure()
        }
    }
    @Published var manualShutter = false {
        didSet {
            guard manualShutter != oldValue else { return }
            if manualShutter { duration = readout.duration }
            applyExposure()
        }
    }
    @Published var iso: Double = 100 { didSet { applyExposure() } }
    @Published var duration: Double = 1.0 / 60 { didSet { applyExposure() } }

    /// Locking starts from the current auto value, so the first touch of the slider is a plain lock.
    @Published var manualWhiteBalance = false {
        didSet {
            guard manualWhiteBalance != oldValue else { return }
            if manualWhiteBalance, readout.temperature > 0 {
                temperature = readout.temperature.clamped(WhiteBalance.kelvinRange.lowerBound, WhiteBalance.kelvinRange.upperBound)
            }
            applyWhiteBalance()
        }
    }
    @Published var temperature: Double = 5500 { didSet { applyWhiteBalance() } }

    var whiteBalance: WhiteBalance {
        manualWhiteBalance ? .temperature(temperature) : .auto
    }

    var exposure: Exposure {
        switch (manualISO, manualShutter) {
        case (false, false): .auto
        case (true, true): .manual(iso: iso, duration: duration)
        case (false, true): .shutterPriority(duration: duration)
        case (true, false): .isoPriority(iso: iso)
        }
    }
    @Published var exposureBias: Double = 0 { didSet { service.setExposureBias(exposureBias) } }

    @Published var manualFocus = false {
        didSet {
            guard manualFocus != oldValue else { return }
            if manualFocus { lensPosition = readout.lensPosition }
            applyFocus()
        }
    }
    @Published var lensPosition: Double = 0.5 { didSet { if manualFocus { applyFocus() } } }

    @Published var format = DevelopedFormat(rawValue: UserDefaults.standard.string(forKey: Keys.format) ?? "") ?? .heic {
        didSet { UserDefaults.standard.set(format.rawValue, forKey: Keys.format) }
    }
    @Published var keepRAW = UserDefaults.standard.object(forKey: Keys.keepRAW) as? Bool ?? true {
        didSet { UserDefaults.standard.set(keepRAW, forKey: Keys.keepRAW) }
    }
    /// Lossy quality for HEIC/JPEG. Measured on a 12MP ISO 4000 frame (size / luma PSNR vs lossless):
    /// HEIC .92 → 9.5 MB / 42.8 dB, .88 → 7.2 MB / 41.2 dB, .85 → 4.8 MB / 38.3 dB;
    /// JPEG .95 → 7.9 MB / 40.4 dB, .90 → 7.3 MB / 39.8 dB, .80 → 5.8 MB / 38.3 dB.
    /// From .85 down HEVC smooths fine grain (the codec itself acts as noise reduction); JPEG degrades gradually.
    @Published var quality = UserDefaults.standard.object(forKey: Keys.quality) as? Double ?? 0.88 {
        didSet { UserDefaults.standard.set(quality, forKey: Keys.quality) }
    }

    @Published var style = DevelopStyle(rawValue: UserDefaults.standard.string(forKey: Keys.style) ?? "") ?? .own {
        didSet { UserDefaults.standard.set(style.rawValue, forKey: Keys.style) }
    }

    @Published var saveLocation = UserDefaults.standard.bool(forKey: Keys.saveLocation) {
        didSet {
            UserDefaults.standard.set(saveLocation, forKey: Keys.saveLocation)
            location.setEnabled(saveLocation)
        }
    }

    @Published private(set) var flash = Flash(rawValue: UserDefaults.standard.string(forKey: Keys.flash) ?? "") ?? .off {
        didSet {
            UserDefaults.standard.set(flash.rawValue, forKey: Keys.flash)
            service.setFlash(flash)
        }
    }

    var outputLabel: String {
        keepRAW ? "RAW+" + format.title : format.title
    }

    private enum Keys {
        static let format = "outputFormat"
        static let keepRAW = "keepRAW"
        static let quality = "quality"
        static let saveLocation = "saveLocation"
        static let flash = "flash"
        static let style = "developStyle"
    }

    var backLenses: [Lens] { lenses.filter { !$0.isFront } }

    /// Each back lens, plus 2× cropped from the main camera when no lens sits near 2×.
    var zoomStops: [ZoomStop] {
        var stops = backLenses.map { ZoomStop(lens: $0, digitalZoom: 1) }
        if let main = backLenses.first(where: \.isMain), !backLenses.contains(where: { (1.5...2.5).contains($0.zoom) }) {
            stops.append(ZoomStop(lens: main, digitalZoom: 2))
        }
        return stops.sorted { $0.zoom < $1.zoom }
    }

    var zoomStop: ZoomStop? {
        state.map { ZoomStop(lens: $0.lens, digitalZoom: digitalZoom) }
    }
    var frontLens: Lens? { lenses.first(where: \.isFront) }

    private var messageTask: Task<Void, Never>?
    private var lastBackLens: Lens?
    private var paused = false

    func start() async {
        saveLeftovers()
        guard await AVCaptureDevice.requestAccess(for: .video) else {
            phase = .denied
            return
        }
        orientation.start()
        CaptureFiles.removeTestBuildCopies()
        location.onDenied = { [weak self] in
            self?.saveLocation = false
            self?.show(String(localized: "Location access is off. Allow it in Settings."))
        }
        location.setEnabled(saveLocation)
        service.setFlash(flash)

        lenses = await service.lenses()
        guard let main = backLenses.first(where: \.isMain) ?? lenses.first else {
            phase = .failed(CameraError.noCamera.localizedDescription)
            return
        }
        do {
            state = try await service.select(lensID: main.id)
            phase = .running
            gallery.refresh()
        } catch {
            phase = .failed(error.localizedDescription)
            return
        }

        while !Task.isCancelled {
            if !paused {
                let current = await service.readout()
                if current != live.value { live.value = current }
            }
            try? await Task.sleep(for: .milliseconds(150))
        }
    }

    /// While the gallery or a review covers the preview, the camera stops (like the stock camera).
    func setPaused(_ paused: Bool) {
        guard paused != self.paused else { return }
        self.paused = paused
        service.setPaused(paused)
    }

    func toggleFacing() {
        guard let current = state?.lens else { return }
        if current.isFront {
            if let back = lastBackLens ?? backLenses.first(where: \.isMain) { select(back) }
        } else if let frontLens {
            select(frontLens)
        }
    }

    func select(_ stop: ZoomStop) {
        select(stop.lens, digitalZoom: stop.digitalZoom)
    }

    func select(_ lens: Lens, digitalZoom: Double = 1) {
        guard lens != state?.lens || digitalZoom != self.digitalZoom else { return }
        UISelectionFeedbackGenerator().selectionChanged()
        guard lens != state?.lens else {
            self.digitalZoom = digitalZoom
            return
        }
        if let current = state?.lens, !current.isFront { lastBackLens = current }
        Task {
            do {
                state = try await service.select(lensID: lens.id)
                self.digitalZoom = digitalZoom
                manualISO = false
                manualShutter = false
                manualFocus = false
                service.setExposureBias(exposureBias)
                // The light didn't change with the lens, so a locked white balance carries over.
                service.setWhiteBalance(whiteBalance)
            } catch {
                show(error.localizedDescription)
            }
        }
    }

    /// Off → auto → on, the stock camera's order.
    func cycleFlash() {
        let previous = flash
        flash = switch flash {
        case .off: .auto
        case .auto: .on
        case .on: .off
        }
        UISelectionFeedbackGenerator().selectionChanged()
        if previous == .off, manualISO || manualShutter || manualWhiteBalance {
            show(String(localized: "With flash, the camera sets exposure and white balance itself"))
        }
    }

    func focus(at devicePoint: CGPoint) {
        guard (0...1).contains(devicePoint.x), (0...1).contains(devicePoint.y) else { return }
        manualFocus = false
        // Moving the metering point needs auto exposure; priority modes keep their own metering.
        service.focus(at: devicePoint, meterExposure: exposure == .auto)
    }

    var canCapture: Bool {
        state?.raw != nil && !isExposing && shotsInFlight < Self.maxShotsInFlight
    }

    func capture() {
        guard canCapture else { return }
        shotNumber += 1
        let number = shotNumber
        isExposing = true
        shotsInFlight += 1
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        let orientation = orientation.orientation
        let format = format
        let keepRAW = keepRAW
        let quality = quality
        let style = style
        let zoom = digitalZoom
        let location = saveLocation ? location.usableLocation : nil
        let exposed: @Sendable () -> Void = { [weak self] in
            Task { @MainActor in self?.endExposure(of: number) }
        }
        let backgroundTime = BackgroundTime("Shot")

        Task {
            defer { backgroundTime.end() }
            let shot: CapturedRAW
            do {
                shot = try await service.capture(rotationAngle: orientation.captureAngle, location: location, exposed: exposed)
            } catch {
                endExposure(of: number)
                shotsInFlight -= 1
                show(error.localizedDescription)
                return
            }
            endExposure(of: number)
            shotsInFlight -= 1

            developing += 1
            defer { developing -= 1 }
            let developed = try? await darkroom.develop(
                dng: shot.dng,
                orientation: shot.orientation,
                as: format,
                quality: quality,
                location: location,
                style: style,
                zoom: zoom
            )
            // Cleared on failure so the thumbnail doesn't keep showing the previous shot.
            lastShot = developed.map {
                ReviewShot(
                    data: $0.data,
                    format: $0.format,
                    thumbnail: $0.thumbnail,
                    kind: shot.kind,
                    iso: shot.iso,
                    exposureTime: shot.exposureTime,
                    clippedFraction: shot.clippedFraction
                )
            }
            // A failed development must not lose the shot: keep the DNG regardless of the setting.
            let raw = keepRAW || developed == nil ? shot.dng : nil
            do {
                let savedSeparately = try await PhotoLibrary.save(
                    raw: raw,
                    developed: developed,
                    style: developed?.style.title,
                    location: location
                )
                // Only now: until Photos has a copy, the file is the shot, and the next launch saves what's left.
                CaptureFiles.remove(shot.dng)
                gallery.refresh()
                // Success is silent, like the stock camera; only say something when the result differs from the settings.
                if developed == nil {
                    show(String(localized: "Development failed, saved the DNG only"))
                } else if savedSeparately {
                    show(String(localized: "Photos didn't accept the RAW pair, saved as two photos"))
                }
            } catch {
                show(error.localizedDescription)
            }
        }
    }

    /// Shots an earlier session didn't get into Photos, because it ended mid-queue or saving failed, are
    /// developed with the current settings and saved. Listed before this session can capture, so nothing in
    /// flight is picked up. A file Photos keeps rejecting is set aside so it doesn't fail every launch.
    private func saveLeftovers() {
        let leftovers = CaptureFiles.leftovers()
        guard !leftovers.isEmpty else { return }
        let format = format
        let keepRAW = keepRAW
        let quality = quality
        let style = style
        Task {
            var failure: Error?
            var setAside = false
            for url in leftovers {
                // shortcut: develops uncropped, a shot taken at 2x digital zoom comes back at 1x; the DNG keeps the full frame anyway.
                let developed = try? await darkroom.develop(
                    dng: url,
                    orientation: DNG.orientation(of: url),
                    as: format,
                    quality: quality,
                    location: nil,
                    style: style,
                    zoom: 1
                )
                do {
                    _ = try await PhotoLibrary.save(
                        raw: keepRAW || developed == nil ? url : nil,
                        developed: developed,
                        style: developed?.style.title,
                        location: nil
                    )
                    CaptureFiles.remove(url)
                } catch let error as PhotoLibrary.AccessDenied {
                    // Not the file's fault: everything waits for access.
                    failure = error
                    break
                } catch {
                    if CaptureFiles.setAsideAfterFailedSave(url) { setAside = true } else { failure = error }
                }
            }
            gallery.refresh()
            if setAside {
                show(String(localized: "Some shots couldn't be saved to Photos. They're in Files, On My iPhone, Raw."))
            } else if let failure {
                show(failure.localizedDescription)
            }
        }
    }

    /// A late report from an earlier shot must not end the current one's exposure.
    private func endExposure(of number: Int) {
        if number == shotNumber { isExposing = false }
    }

    private func applyExposure() {
        service.setExposure(exposure)
    }

    private func applyWhiteBalance() {
        service.setWhiteBalance(whiteBalance)
    }

    private func applyFocus() {
        service.setFocus(manualFocus ? lensPosition : nil)
    }

    func show(_ text: String) {
        message = text
        messageTask?.cancel()
        messageTask = Task {
            try? await Task.sleep(for: .seconds(3))
            guard !Task.isCancelled else { return }
            message = nil
        }
    }
}

/// Background time for one shot, from shutter to Photos. Without it, leaving the app freezes development
/// until the next visit, and if the system ends the app meanwhile, the next launch saves the DNG.
@MainActor
private final class BackgroundTime {
    private var task = UIBackgroundTaskIdentifier.invalid

    init(_ name: String) {
        // Ended on expiry too, or iOS terminates the app; an unfinished shot resumes on return or waits on disk.
        task = UIApplication.shared.beginBackgroundTask(withName: name) { self.end() }
    }

    func end() {
        guard task != .invalid else { return }
        UIApplication.shared.endBackgroundTask(task)
        task = .invalid
    }
}
