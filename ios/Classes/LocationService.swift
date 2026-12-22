import CoreLocation
import UIKit

// MARK: - Configuration

/// Persisted configuration for location tracking, survives app restarts.
struct LocationServiceConfig: Codable {
    var accuracy: Int = 0
    var intervalMs: Int = 60000
    var distanceFilter: Double = 10.0
    var mode: Int = 1
    var enableMotionDetection: Bool = true
    var stillnessTimeoutMin: Int = 5          // minutes before declaring stationary
    var stillnessRadiusMeters: Double = 25.0
    var heartbeatInterval: Int = 0    // seconds; 0 = disabled
    var pausesLocationUpdatesAutomatically: Bool = false
    var activityType: Int = 0         // CLActivityType raw value
    var stopOnTerminate: Bool = false
    var keepAwake: Bool = false
    var significantChangesOnly: Bool = false
    var showsBackgroundLocationIndicator: Bool = true

    // GPS filtering
    var locationFilterEnabled: Bool = true
    var maxAccuracy: Double = 100.0   // meters
    var maxSpeed: Double = 83.33      // m/s (~300 km/h)

    // Power policy
    var motionActivityWake: Bool = true       // confident activity re-arms GPS when stationary
    var speedAdaptiveAccuracy: Bool = true    // driving speed relaxes desiredAccuracy
    var lowBatterySlcOnly: Bool = true        // below threshold → SLC-only regardless of motion
    var lowBatteryThreshold: Double = 0.20    // 0.0–1.0

    static let userDefaultsKey = "libre_location_config"

    init() {}

    // decodeIfPresent everywhere: a config persisted by an older plugin
    // version must still decode after upgrade, or tracking restore dies.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = LocationServiceConfig()
        accuracy = try c.decodeIfPresent(Int.self, forKey: .accuracy) ?? d.accuracy
        intervalMs = try c.decodeIfPresent(Int.self, forKey: .intervalMs) ?? d.intervalMs
        distanceFilter = try c.decodeIfPresent(Double.self, forKey: .distanceFilter) ?? d.distanceFilter
        mode = try c.decodeIfPresent(Int.self, forKey: .mode) ?? d.mode
        enableMotionDetection = try c.decodeIfPresent(Bool.self, forKey: .enableMotionDetection) ?? d.enableMotionDetection
        stillnessTimeoutMin = try c.decodeIfPresent(Int.self, forKey: .stillnessTimeoutMin) ?? d.stillnessTimeoutMin
        stillnessRadiusMeters = try c.decodeIfPresent(Double.self, forKey: .stillnessRadiusMeters) ?? d.stillnessRadiusMeters
        heartbeatInterval = try c.decodeIfPresent(Int.self, forKey: .heartbeatInterval) ?? d.heartbeatInterval
        pausesLocationUpdatesAutomatically = try c.decodeIfPresent(Bool.self, forKey: .pausesLocationUpdatesAutomatically) ?? d.pausesLocationUpdatesAutomatically
        activityType = try c.decodeIfPresent(Int.self, forKey: .activityType) ?? d.activityType
        stopOnTerminate = try c.decodeIfPresent(Bool.self, forKey: .stopOnTerminate) ?? d.stopOnTerminate
        keepAwake = try c.decodeIfPresent(Bool.self, forKey: .keepAwake) ?? d.keepAwake
        significantChangesOnly = try c.decodeIfPresent(Bool.self, forKey: .significantChangesOnly) ?? d.significantChangesOnly
        showsBackgroundLocationIndicator = try c.decodeIfPresent(Bool.self, forKey: .showsBackgroundLocationIndicator) ?? d.showsBackgroundLocationIndicator
        locationFilterEnabled = try c.decodeIfPresent(Bool.self, forKey: .locationFilterEnabled) ?? d.locationFilterEnabled
        maxAccuracy = try c.decodeIfPresent(Double.self, forKey: .maxAccuracy) ?? d.maxAccuracy
        maxSpeed = try c.decodeIfPresent(Double.self, forKey: .maxSpeed) ?? d.maxSpeed
        motionActivityWake = try c.decodeIfPresent(Bool.self, forKey: .motionActivityWake) ?? d.motionActivityWake
        speedAdaptiveAccuracy = try c.decodeIfPresent(Bool.self, forKey: .speedAdaptiveAccuracy) ?? d.speedAdaptiveAccuracy
        lowBatterySlcOnly = try c.decodeIfPresent(Bool.self, forKey: .lowBatterySlcOnly) ?? d.lowBatterySlcOnly
        lowBatteryThreshold = try c.decodeIfPresent(Double.self, forKey: .lowBatteryThreshold) ?? d.lowBatteryThreshold
    }

    func save() {
        if let data = try? JSONEncoder().encode(self) {
            UserDefaults.standard.set(data, forKey: Self.userDefaultsKey)
        }
    }

    static func load() -> LocationServiceConfig? {
        guard let data = UserDefaults.standard.data(forKey: Self.userDefaultsKey) else { return nil }
        return try? JSONDecoder().decode(LocationServiceConfig.self, from: data)
    }

    static func clear() {
        UserDefaults.standard.removeObject(forKey: Self.userDefaultsKey)
    }
}

// MARK: - LocationService

/// Production-grade CLLocationManager wrapper with background tracking,
/// heartbeat, significant location changes, motion-aware accuracy,
/// and app termination recovery.
final class LocationService: NSObject, CLLocationManagerDelegate {

    // MARK: Public State

    private(set) var isTracking = false
    private(set) var isMoving = true

    // MARK: Private

    private let locationManager = CLLocationManager()
    private var onPosition: (([String: Any]) -> Void)?
    private var onProviderChange: (([String: Any]) -> Void)?
    private var onMotionChange: (([String: Any]) -> Void)?
    private var onHeartbeat: (([String: Any]) -> Void)?
    private var onPermissionChange: ((Int) -> Void)?

    private var oneShotCallbacks: [(([String: Any]) -> Void)] = []
    private var oneShotSamples: [[String: Any]] = []
    private var oneShotSamplesNeeded: Int = 1
    private var oneShotTimeout: Timer?
    private var oneShotAccuracy: CLLocationAccuracy = kCLLocationAccuracyBest
    private var oneShotMaxAge: TimeInterval = 0

    private var permissionCallback: ((Int) -> Void)?
    /// Set while a "Change to Always Allow" request waits for an answer.
    private var alwaysEscalation: AlwaysEscalation?

    /// Seconds to wait for the Always prompt to appear before settling the
    /// request with the current status. iOS shows that prompt at most once.
    static let alwaysPromptGraceSeconds: TimeInterval = 1.0
    /// Seconds to wait after the prompt closes for the delegate to report a
    /// change. Keeping "While Using" reports no change at all.
    static let alwaysPromptSettleSeconds: TimeInterval = 0.5

    private var config = LocationServiceConfig()

    private var heartbeatTimer: DispatchSourceTimer?
    private var lastEmittedLocation: CLLocation?
    private var keepAwakeTimer: DispatchSourceTimer?

    // Stop detection
    private var lastMovementDate = Date()
    private var stopDetectionTimer: Timer?
    private var lastMotionProbeDate: Date?

    // Home geofence (stationary wake)
    private static let homeGeofenceId = "libre_home_geofence"
    private var homeGeofenceCenter: CLLocation?

    // Kalman filter
    private var kalmanFilter = KalmanFilter()

    // Low-battery SLC-only mode (transient, re-evaluated from battery state)
    private(set) var lowBatteryActive = false

    // Speed-adaptive accuracy currently applied (nil = preset accuracy)
    private var appliedAccuracy: CLLocationAccuracy?

    // State persistence
    private static let isTrackingKey = "libre_location_is_tracking"

    // MARK: - Init

    init(onPosition: @escaping ([String: Any]) -> Void,
         onProviderChange: (([String: Any]) -> Void)? = nil,
         onMotionChange: (([String: Any]) -> Void)? = nil,
         onHeartbeat: (([String: Any]) -> Void)? = nil,
         onPermissionChange: ((Int) -> Void)? = nil) {
        self.onPosition = onPosition
        self.onProviderChange = onProviderChange
        self.onMotionChange = onMotionChange
        self.onHeartbeat = onHeartbeat
        self.onPermissionChange = onPermissionChange
        super.init()
        locationManager.delegate = self
        // Enable battery monitoring so we can include level/charging in every position
        UIDevice.current.isBatteryMonitoringEnabled = true
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(batteryDidChange),
            name: UIDevice.batteryLevelDidChangeNotification,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(batteryDidChange),
            name: UIDevice.batteryStateDidChangeNotification,
            object: nil
        )
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    // MARK: - Database Flush

    /// Flush undelivered locations from the database. Returns them and marks as delivered.
    func flushUndeliveredLocations() -> [[String: Any]] {
        let undelivered = LocationDatabase.shared.getUndelivered()
        if !undelivered.isEmpty {
            let ids = undelivered.compactMap { $0["_dbId"] as? Int64 }
            LocationDatabase.shared.markDelivered(ids)
            LibreLocationPlugin.log("Flushed \(undelivered.count) undelivered locations from DB")
        }
        return undelivered
    }

    // MARK: - App Termination Recovery

    func restoreTrackingIfNeeded() {
        guard UserDefaults.standard.bool(forKey: Self.isTrackingKey),
              let saved = LocationServiceConfig.load()
        else { return }
        config = saved
        applyConfigAndStart()
        LibreLocationPlugin.log("Restored tracking after app relaunch")
    }

    // MARK: - Start / Stop

    func startTracking(
        accuracy: Int,
        intervalMs: Int,
        distanceFilter: Double,
        mode: Int,
        enableMotionDetection: Bool = true
    ) {
        kalmanFilter.reset()
        config.accuracy = accuracy
        config.intervalMs = intervalMs
        config.distanceFilter = distanceFilter
        config.mode = mode
        config.enableMotionDetection = enableMotionDetection
        config.save()
        UserDefaults.standard.set(true, forKey: Self.isTrackingKey)

        applyConfigAndStart()
    }

    func stopTracking() {
        guard isTracking else { return }
        isTracking = false
        lowBatteryActive = false
        appliedAccuracy = nil
        UserDefaults.standard.set(false, forKey: Self.isTrackingKey)
        LocationServiceConfig.clear()

        locationManager.stopUpdatingLocation()
        locationManager.stopMonitoringSignificantLocationChanges()
        removeHomeGeofence()
        homeGeofenceCenter = nil
        stopHeartbeat()
        stopKeepAwake()
        stopStopDetectionTimer()
    }

    /// Dynamically update configuration without stopping/starting.
    func setConfig(_ args: [String: Any]) {
        if let v = args["accuracy"] as? Int { config.accuracy = v }
        if let v = args["intervalMs"] as? Int { config.intervalMs = v }
        if let v = args["distanceFilter"] as? Double { config.distanceFilter = v }
        if let v = args["mode"] as? Int { config.mode = v }
        if let v = args["enableMotionDetection"] as? Bool { config.enableMotionDetection = v }
        if let v = args["stillnessTimeoutMin"] as? Int { config.stillnessTimeoutMin = v }
        if let v = args["stillnessRadiusMeters"] as? Double { config.stillnessRadiusMeters = v }
        if let v = args["heartbeatInterval"] as? Int { config.heartbeatInterval = v }
        if let v = args["pausesLocationUpdatesAutomatically"] as? Bool {
            config.pausesLocationUpdatesAutomatically = v
        }
        if let v = args["activityType"] as? Int { config.activityType = v }
        if let v = args["stopOnTerminate"] as? Bool { config.stopOnTerminate = v }
        if let v = args["keepAwake"] as? Bool { config.keepAwake = v }
        if let v = args["significantChangesOnly"] as? Bool { config.significantChangesOnly = v }
        if let v = args["showsBackgroundLocationIndicator"] as? Bool {
            config.showsBackgroundLocationIndicator = v
        }
        if let v = args["locationFilterEnabled"] as? Bool { config.locationFilterEnabled = v }
        if let v = args["maxAccuracy"] as? Double { config.maxAccuracy = v }
        if let v = args["maxSpeed"] as? Double { config.maxSpeed = v }
        if let v = args["motionActivityWake"] as? Bool { config.motionActivityWake = v }
        if let v = args["speedAdaptiveAccuracy"] as? Bool { config.speedAdaptiveAccuracy = v }
        if let v = args["lowBatterySlcOnly"] as? Bool { config.lowBatterySlcOnly = v }
        if let v = args["lowBatteryThreshold"] as? Double { config.lowBatteryThreshold = v }

        config.save()

        if isTracking {
            applyConfigToRunningSession()
        }
    }

    // MARK: - getCurrentPosition

    func getCurrentPosition(
        accuracy: Int,
        samples: Int = 1,
        timeout: Int = 30,
        maximumAge: Int = 0,
        callback: @escaping ([String: Any]) -> Void
    ) {
        // Check cached location first if maximumAge > 0
        if maximumAge > 0, let cached = lastEmittedLocation {
            let age = Date().timeIntervalSince(cached.timestamp)
            if age <= Double(maximumAge) / 1000.0 {
                callback(locationToMap(cached))
                return
            }
        }

        oneShotSamplesNeeded = max(1, samples)
        oneShotSamples = []
        oneShotCallbacks.append(callback)

        switch accuracy {
        case 0: oneShotAccuracy = kCLLocationAccuracyBest
        case 1: oneShotAccuracy = kCLLocationAccuracyNearestTenMeters
        case 2: oneShotAccuracy = kCLLocationAccuracyHundredMeters
        case 3: oneShotAccuracy = kCLLocationAccuracyKilometer
        case 4: oneShotAccuracy = kCLLocationAccuracyBestForNavigation
        default: oneShotAccuracy = kCLLocationAccuracyBest
        }

        oneShotMaxAge = Double(maximumAge) / 1000.0

        // Use requestLocation for one-shot
        let savedAccuracy = locationManager.desiredAccuracy
        locationManager.desiredAccuracy = oneShotAccuracy
        locationManager.requestLocation()

        // Timeout (timeout is in seconds from Dart)
        oneShotTimeout?.invalidate()
        oneShotTimeout = Timer.scheduledTimer(withTimeInterval: TimeInterval(timeout), repeats: false) { [weak self] _ in
            self?.resolveOneShot()
        }

        // Restore accuracy after a brief delay
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            if self?.isTracking == true {
                self?.locationManager.desiredAccuracy = savedAccuracy
            }
        }
    }

    // MARK: - Motion State

    /// Called by MotionDetector. Raw accelerometer motion is too noisy to
    /// re-engage continuous GPS directly, but while stationary it triggers a
    /// throttled one-shot probe; if the resulting fix is beyond stillnessRadius
    /// didUpdateLocations re-arms. This covers movement too small/slow for
    /// activity recognition, SLC, or geofence exit.
    func onMotionDetected() {
        guard isTracking, !lowBatteryActive, !isMoving else { return }
        let now = Date()
        if let last = lastMotionProbeDate, now.timeIntervalSince(last) < 30 { return }
        lastMotionProbeDate = now
        locationManager.requestLocation()
    }

    /// Called by MotionDetector — NO-OP.
    /// Stop detection is GPS-speed-only now.
    func onStillnessDetected() {
        // No-op: stop detection uses GPS speed only
    }

    /// Activity-recognition wake: a confident walking/running/cycling/driving
    /// report while stationary re-arms continuous GPS without waiting for an
    /// SLC tick or geofence exit. Stillness reports stay advisory — GPS-speed
    /// stop detection owns the stationary edge.
    func onActivityDetected(activity: String, confidence: Int) {
        guard isTracking, config.motionActivityWake, !lowBatteryActive, !isMoving else { return }
        switch activity {
        case "walking", "running", "on_bicycle", "in_vehicle":
            LibreLocationPlugin.log("Activity \(activity) (\(confidence)%) while stationary — re-arming GPS")
            transitionToMoving()
        default:
            break
        }
    }

    // MARK: - Low-Battery Power Save

    @objc private func batteryDidChange() {
        evaluateBatteryPolicy()
    }

    /// Below the threshold (and not charging) drop to SLC-only regardless of
    /// motion state — the Life360 behavior. Restores on charge or recovery
    /// past threshold + 5% (hysteresis).
    private func evaluateBatteryPolicy() {
        guard config.lowBatterySlcOnly, isTracking else { return }
        let device = UIDevice.current
        let level = Double(device.batteryLevel)
        guard level >= 0 else { return }  // -1 = unknown (simulator)
        let charging = device.batteryState == .charging || device.batteryState == .full

        if !lowBatteryActive && !charging && level <= config.lowBatteryThreshold {
            lowBatteryActive = true
            LibreLocationPlugin.log("Battery \(Int(level * 100))% — entering SLC-only power save")
            locationManager.stopUpdatingLocation()
            locationManager.startMonitoringSignificantLocationChanges()
            stopStopDetectionTimer()
        } else if lowBatteryActive && (charging || level >= config.lowBatteryThreshold + 0.05) {
            lowBatteryActive = false
            LibreLocationPlugin.log("Battery recovered (\(Int(level * 100))%, charging=\(charging)) — leaving SLC-only power save")
            // Re-arm active GPS and re-establish a stationary anchor rather than
            // trusting a possibly-stale isMoving flag.
            if isMoving {
                appliedAccuracy = nil
                locationManager.desiredAccuracy = accuracyForConfig()
                locationManager.startUpdatingLocation()
                lastMovementDate = Date()
                restartStopDetectionTimer()
            } else if let loc = lastEmittedLocation {
                dropHomeGeofence(at: loc)
            } else {
                locationManager.requestLocation()
            }
        }
    }

    /// Manually override motion state (setMoving API).
    func setMoving(moving: Bool) {
        guard isTracking else { return }
        if moving {
            guard !isMoving else { return }
            transitionToMoving()
        } else {
            guard isMoving else { return }
            transitionToStationary()
        }
    }

    // MARK: - Permissions

    func checkPermission() -> Int {
        return permissionInt()
    }

    func requestPermission(callback: @escaping (Int) -> Void) {
        startPermissionRequest(callback: callback)
    }

    func requestAlwaysPermission(callback: @escaping (Int) -> Void) {
        startPermissionRequest(callback: callback)
    }

    /// Asks for WhenInUse, then Always. Every call gets exactly one answer.
    private func startPermissionRequest(callback: @escaping (Int) -> Void) {
        // A newer request replaces an unanswered one; answer the old caller too.
        completePermissionRequest(permissionInt())

        let status = permissionInt()
        switch status {
        case 0:
            // Not determined: ask for WhenInUse first. The delegate escalates.
            permissionCallback = callback
            locationManager.requestWhenInUseAuthorization()
        case 2:
            permissionCallback = callback
            escalateToAlways()
        default:
            // Always (3) or denied (1): nothing to ask.
            callback(status)
        }
    }

    /// Requests Always and makes sure the pending request is answered.
    ///
    /// iOS sends no delegate callback when it skips the Always prompt (it shows
    /// it at most once per install) or when the user keeps "While Using". In
    /// both cases the status stays WhenInUse, so the request is settled from
    /// the app's active state instead of waiting for the delegate forever.
    private func escalateToAlways() {
        cancelAlwaysEscalation()
        let escalation = AlwaysEscalation()
        alwaysEscalation = escalation

        let center = NotificationCenter.default
        escalation.observers.append(center.addObserver(
            forName: UIApplication.willResignActiveNotification, object: nil, queue: .main
        ) { [weak escalation] _ in
            // The prompt is on screen; wait for it to close.
            escalation?.promptShown = true
            escalation?.fallback?.cancel()
        })
        escalation.observers.append(center.addObserver(
            forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main
        ) { [weak self, weak escalation] _ in
            guard let self = self, let escalation = escalation, escalation.promptShown else { return }
            self.scheduleAlwaysFallback(after: Self.alwaysPromptSettleSeconds)
        })

        locationManager.requestAlwaysAuthorization()
        scheduleAlwaysFallback(after: Self.alwaysPromptGraceSeconds)
    }

    private func scheduleAlwaysFallback(after delay: TimeInterval) {
        guard let escalation = alwaysEscalation else { return }
        escalation.fallback?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self = self else { return }
            self.completePermissionRequest(self.permissionInt())
        }
        escalation.fallback = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func cancelAlwaysEscalation() {
        guard let escalation = alwaysEscalation else { return }
        escalation.fallback?.cancel()
        escalation.observers.forEach { NotificationCenter.default.removeObserver($0) }
        alwaysEscalation = nil
    }

    /// Answers the pending request once and clears it.
    private func completePermissionRequest(_ status: Int) {
        cancelAlwaysEscalation()
        guard let callback = permissionCallback else { return }
        permissionCallback = nil
        callback(status)
    }

    /// Exposed for tests: whether a request is waiting for an answer.
    var hasPendingPermissionRequest: Bool { permissionCallback != nil }

    // MARK: - Temporary Full Accuracy (iOS 14+)

    @available(iOS 14.0, *)
    func requestTemporaryFullAccuracy(purposeKey: String, callback: @escaping (Int) -> Void) {
        locationManager.requestTemporaryFullAccuracyAuthorization(withPurposeKey: purposeKey) { [weak self] error in
            if let error = error {
                LibreLocationPlugin.log("requestTemporaryFullAccuracy error: \(error.localizedDescription)")
            }
            let auth = self?.locationManager.accuracyAuthorization ?? .reducedAccuracy
            // 0 = fullAccuracy, 1 = reducedAccuracy
            callback(auth == .fullAccuracy ? 0 : 1)
        }
    }

    // MARK: - CLLocationManagerDelegate

    func locationManager(_ manager: CLLocationManager, didExitRegion region: CLRegion) {
        if region.identifier == Self.homeGeofenceId {
            LibreLocationPlugin.log("Home geofence EXIT — transitioning to MOVING")
            transitionToMoving()
            return
        }
    }

    func locationManager(_ manager: CLLocationManager, monitoringDidFailFor region: CLRegion?, withError error: Error) {
        guard region?.identifier == Self.homeGeofenceId else { return }
        // Region monitoring unavailable/failed — fall back to SLC-only re-arm.
        LibreLocationPlugin.log("Home geofence monitoring failed: \(error.localizedDescription) — SLC fallback")
        locationManager.startMonitoringSignificantLocationChanges()
    }

    func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard let location = locations.last else { return }

        // SLC distance check when stationary: if we've moved beyond stillnessRadius, wake up
        if !isMoving {
            if let homeCenter = homeGeofenceCenter {
                let distance = location.distance(from: homeCenter)
                if distance > config.stillnessRadiusMeters {
                    if lowBatteryActive {
                        homeGeofenceCenter = location
                        dropHomeGeofence(at: location)
                    } else {
                        LibreLocationPlugin.log("SLC exit detected — distance \(distance)m from home")
                        transitionToMoving()
                        return
                    }
                }
            } else {
                // No wake anchor yet (went stationary before a fix landed). Establish
                // it from this fix so future SLC ticks / geofence exit can re-arm.
                homeGeofenceCenter = location
                dropHomeGeofence(at: location)
            }
        }

        // Filter out old/inaccurate readings
        let age = abs(location.timestamp.timeIntervalSinceNow)
        if age > 30 && oneShotCallbacks.isEmpty {
            return  // stale
        }

        // GPS filtering (skip for one-shot requests)
        if config.locationFilterEnabled && oneShotCallbacks.isEmpty {
            // Reject negative horizontalAccuracy (invalid from CLLocationManager)
            if location.horizontalAccuracy < 0 {
                return
            }

            // Reject locations with accuracy worse than threshold
            if location.horizontalAccuracy > config.maxAccuracy {
                return
            }

            // Speed/distance checks against last emitted location
            if let last = lastEmittedLocation {
                let timeDelta = location.timestamp.timeIntervalSince(last.timestamp)
                if timeDelta > 0 {
                    let distance = location.distance(from: last)
                    let impliedSpeed = distance / timeDelta

                    // Reject impossible speed
                    if impliedSpeed > config.maxSpeed {
                        return
                    }

                    // Distance filter: don't emit if distance < distanceFilter
                    if distance < config.distanceFilter {
                        return
                    }
                }
            }
        }

        // Apply Kalman filter for GPS smoothing
        let smoothed = applyKalmanFilter(location)
        let data = locationToMap(smoothed)
        lastEmittedLocation = smoothed

        // Flush any pending motion change now that we have a position
        flushPendingMotionChange()

        // One-shot handling
        if !oneShotCallbacks.isEmpty {
            oneShotSamples.append(data)
            if oneShotSamples.count >= oneShotSamplesNeeded {
                resolveOneShot()
            }
            return
        }

        // Regular tracking emission
        onPosition?(data)

        // Persist to SQLite database
        LocationDatabase.shared.insertLocation(data)

        // Update movement timestamp if actually moving
        if location.speed > 0.5 {
            lastMovementDate = Date()
        }

        applySpeedAdaptiveAccuracy(location)
    }

    /// Driving (~10 m/s+) doesn't need Best — NearestTenMeters tracks a car
    /// fine at a fraction of the power. Drops back to the preset accuracy
    /// below 7 m/s (hysteresis band avoids flapping at city speeds).
    private func applySpeedAdaptiveAccuracy(_ location: CLLocation) {
        guard config.speedAdaptiveAccuracy, isTracking, isMoving, !lowBatteryActive,
              oneShotCallbacks.isEmpty, location.speed >= 0 else { return }
        let base = accuracyForConfig()
        let target: CLLocationAccuracy
        if location.speed >= 10.0 {
            target = max(base, kCLLocationAccuracyNearestTenMeters)
        } else if location.speed <= 7.0 {
            target = base
        } else {
            target = appliedAccuracy ?? base
        }
        if appliedAccuracy != target {
            appliedAccuracy = target
            locationManager.desiredAccuracy = target
            LibreLocationPlugin.log("Speed-adaptive accuracy → \(target) (speed \(location.speed) m/s)")
        }
    }

    func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        LibreLocationPlugin.log("Location error: \(error.localizedDescription)")

        // If one-shot is pending and we have no samples, resolve with error
        if !oneShotCallbacks.isEmpty && oneShotSamples.isEmpty {
            // Check if it's a definitive error
            if let clError = error as? CLError {
                switch clError.code {
                case .denied, .network:
                    resolveOneShotWithError()
                default:
                    break // requestLocation may retry
                }
            }
        }
    }

    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        let perm = permissionInt()

        // Handle permission callback
        if permissionCallback != nil {
            if perm == 0 {
                // Still not determined: the WhenInUse prompt has not been answered.
            } else if perm == 2 && alwaysEscalation == nil {
                // Got WhenInUse, escalate to Always
                escalateToAlways()
            } else {
                completePermissionRequest(perm)
            }
        }

        // Emit permission change
        onPermissionChange?(perm)

        // Emit provider change — format must match Dart ProviderEvent
        let info: [String: Any] = [
            "enabled": CLLocationManager.locationServicesEnabled(),
            "status": perm,
            "gps": CLLocationManager.locationServicesEnabled(),
            "network": CLLocationManager.locationServicesEnabled(),
        ]
        onProviderChange?(info)
    }

    func locationManager(_ manager: CLLocationManager, didFinishDeferredUpdatesWithError error: Error?) {
        if let error = error {
            LibreLocationPlugin.log("Deferred update error: \(error.localizedDescription)")
        }
    }

    /// With pausesLocationUpdatesAutomatically, iOS stops streaming on its own
    /// and will NOT restart it. Fold the native pause into our stationary mode
    /// so SLC / geofence exit / activity recognition can re-arm streaming.
    func locationManagerDidPauseLocationUpdates(_ manager: CLLocationManager) {
        LibreLocationPlugin.log("iOS paused location updates — entering stationary mode")
        guard isTracking, isMoving else { return }
        transitionToStationary()
    }

    func locationManagerDidResumeLocationUpdates(_ manager: CLLocationManager) {
        LibreLocationPlugin.log("iOS resumed location updates")
    }

    // MARK: - Private: Config Application

    private func applyConfigAndStart() {
        isTracking = true
        isMoving = true
        lastMovementDate = Date()
        removeHomeGeofence()
        homeGeofenceCenter = nil

        // Core settings
        applyManagerConfig()

        // Stop existing updates
        locationManager.stopUpdatingLocation()
        locationManager.stopMonitoringSignificantLocationChanges()

        // Start based on mode
        if config.significantChangesOnly || config.mode == 2 {
            locationManager.startMonitoringSignificantLocationChanges()
        } else {
            locationManager.startUpdatingLocation()
            // Also start significant changes as a fallback for termination recovery
            if !config.stopOnTerminate {
                locationManager.startMonitoringSignificantLocationChanges()
            }
        }

        // Heartbeat
        configureHeartbeat()

        // Prevent suspend
        if config.keepAwake {
            startKeepAwake()
        } else {
            stopKeepAwake()
        }

        // Stop detection
        if config.stillnessTimeoutMin > 0 {
            restartStopDetectionTimer()
        }

        // Attempt deferred updates for battery savings
        attemptDeferredUpdates()

        // Battery may already be below threshold at start
        appliedAccuracy = nil
        lowBatteryActive = false
        evaluateBatteryPolicy()
    }

    /// Apply config changes to a running session WITHOUT resetting motion state.
    /// This is called by setConfig() when tracking is active.
    /// Unlike applyConfigAndStart(), this preserves isMoving, home geofence, and stop detection state.
    private func applyConfigToRunningSession() {
        if isMoving {
            applyManagerConfig()
        }
        // Heartbeat and keepAwake can always be updated
        configureHeartbeat()
        if config.keepAwake {
            startKeepAwake()
        } else {
            stopKeepAwake()
        }
        // Update stop detection timer if timeout changed
        if isMoving && config.stillnessTimeoutMin > 0 {
            restartStopDetectionTimer()
        }
    }

    private func accuracyForConfig() -> CLLocationAccuracy {
        switch config.accuracy {
        case 0: return kCLLocationAccuracyBest
        case 1: return kCLLocationAccuracyNearestTenMeters
        case 2: return kCLLocationAccuracyHundredMeters
        case 3: return kCLLocationAccuracyKilometer
        case 4: return kCLLocationAccuracyBestForNavigation
        default: return kCLLocationAccuracyBest
        }
    }

    private func distanceFilterForConfig() -> CLLocationDistance {
        let v = config.distanceFilter
        return v > 0 ? max(v, 5.0) : kCLDistanceFilterNone
    }

    private func applyManagerConfig() {
        appliedAccuracy = nil
        locationManager.desiredAccuracy = accuracyForConfig()
        locationManager.distanceFilter = distanceFilterForConfig()
        locationManager.allowsBackgroundLocationUpdates = true
        locationManager.showsBackgroundLocationIndicator = config.showsBackgroundLocationIndicator
        locationManager.pausesLocationUpdatesAutomatically = config.pausesLocationUpdatesAutomatically
        if let actType = CLActivityType(rawValue: config.activityType) {
            locationManager.activityType = actType
        }
    }

    // MARK: - Heartbeat

    private func configureHeartbeat() {
        stopHeartbeat()

        guard config.heartbeatInterval > 0 else { return }

        let t = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
        t.schedule(deadline: .now() + Double(config.heartbeatInterval),
                   repeating: Double(config.heartbeatInterval),
                   leeway: .seconds(1))
        t.setEventHandler { [weak self] in self?.emitHeartbeat() }
        heartbeatTimer = t
        t.resume()
    }

    private func emitHeartbeat() {
        DispatchQueue.main.async { [weak self] in
            guard let self = self, self.isTracking else { return }

            if let loc = self.lastEmittedLocation {
                let positionData = self.locationToMap(loc)
                let heartbeatData: [String: Any] = [
                    "position": positionData,
                ]
                self.onHeartbeat?(heartbeatData)
            } else {
                self.locationManager.requestLocation()
            }
        }
    }

    private func stopHeartbeat() {
        heartbeatTimer?.cancel()
        heartbeatTimer = nil
    }

    // MARK: - Prevent Suspend

    private func startKeepAwake() {
        stopKeepAwake()
        let t = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
        t.schedule(deadline: .now() + 60.0, repeating: 60.0, leeway: .seconds(5))
        t.setEventHandler { [weak self] in
            DispatchQueue.main.async {
                guard let self = self, self.isTracking else { return }
                self.locationManager.requestLocation()
            }
        }
        keepAwakeTimer = t
        t.resume()
    }

    private func stopKeepAwake() {
        keepAwakeTimer?.cancel()
        keepAwakeTimer = nil
    }

    // MARK: - Motion Change Emission

    /// Queued motion change state waiting for a position fix.
    /// When `emitMotionChange` is called but no position is available yet,
    /// we queue the isMoving flag, request a one-shot location, and emit
    /// the motion change event once the first position arrives.
    private var pendingMotionChange: Bool? = nil

    /// Emits a motion change event containing the current position with isMoving flag.
    /// This must match Dart's Position.fromMap() format since motionChangeStream maps to Stream<Position>.
    ///
    /// If no position is available yet, queues the motion change and requests a
    /// one-shot location. The queued event is emitted when the first position arrives.
    private func emitMotionChange(isMoving: Bool) {
        if let loc = lastEmittedLocation {
            var data = locationToMap(loc)
            data["isMoving"] = isMoving
            onMotionChange?(data)
        } else {
            // No position available yet — queue and request a one-shot fix
            pendingMotionChange = isMoving
            locationManager.requestLocation()
        }
    }

    /// Called after a location is received to flush any pending motion change event.
    private func flushPendingMotionChange() {
        guard let pending = pendingMotionChange, let loc = lastEmittedLocation else { return }
        pendingMotionChange = nil
        var data = locationToMap(loc)
        data["isMoving"] = pending
        onMotionChange?(data)
    }

    // MARK: - Stop Detection

    private func restartStopDetectionTimer() {
        stopStopDetectionTimer()
        guard config.stillnessTimeoutMin > 0 else { return }

        let timeout = TimeInterval(config.stillnessTimeoutMin * 60)
        let elapsed = Date().timeIntervalSince(lastMovementDate)
        let remaining = max(1.0, timeout - elapsed)

        stopDetectionTimer = Timer.scheduledTimer(
            withTimeInterval: remaining,
            repeats: false
        ) { [weak self] _ in
            self?.handleStopTimeout()
        }
    }

    private func stopStopDetectionTimer() {
        stopDetectionTimer?.invalidate()
        stopDetectionTimer = nil
    }

    private func handleStopTimeout() {
        guard isTracking, isMoving else { return }

        let timeout = TimeInterval(config.stillnessTimeoutMin * 60)
        let elapsed = Date().timeIntervalSince(lastMovementDate)

        if elapsed >= timeout {
            // GPS accuracy check: if too poor, delay and retry
            if let loc = lastEmittedLocation,
               loc.horizontalAccuracy > config.stillnessRadiusMeters * 2 {
                LibreLocationPlugin.log("GPS accuracy \(loc.horizontalAccuracy)m too poor for stationary transition, retrying in 30s")
                stopStopDetectionTimer()
                stopDetectionTimer = Timer.scheduledTimer(
                    withTimeInterval: 30.0,
                    repeats: false
                ) { [weak self] _ in
                    self?.handleStopTimeout()
                }
                return
            }
            transitionToStationary()
        } else {
            let remaining = max(1.0, timeout - elapsed)
            stopStopDetectionTimer()
            stopDetectionTimer = Timer.scheduledTimer(
                withTimeInterval: remaining,
                repeats: false
            ) { [weak self] _ in
                self?.handleStopTimeout()
            }
        }
    }

    // MARK: - State Transitions

    private func transitionToStationary() {
        isMoving = false
        emitMotionChange(isMoving: false)

        // Stop active GPS
        locationManager.stopUpdatingLocation()

        // Keep significant location changes as backup wake trigger
        locationManager.startMonitoringSignificantLocationChanges()

        // Drop home geofence at current position
        if let loc = lastEmittedLocation {
            dropHomeGeofence(at: loc)
        } else {
            // No fix yet: request one so didUpdateLocations can establish a wake anchor.
            locationManager.requestLocation()
        }

        // Stop the stop-detection timer (we're already stopped)
        stopStopDetectionTimer()
    }

    private func transitionToMoving() {
        guard isTracking else { return }
        // Power save owns the radios while active; SLC ticks still emit.
        guard !lowBatteryActive else { return }
        isMoving = true
        emitMotionChange(isMoving: true)

        // Remove home geofence
        removeHomeGeofence()
        homeGeofenceCenter = nil

        // Start active GPS
        applyManagerConfig()
        locationManager.startUpdatingLocation()

        // Restart stop detection timer
        lastMovementDate = Date()
        restartStopDetectionTimer()
    }

    // MARK: - Home Geofence

    private func dropHomeGeofence(at location: CLLocation) {
        homeGeofenceCenter = location
        let radius = max(config.stillnessRadiusMeters, 100.0) // iOS min effective ~100m
        let region = CLCircularRegion(
            center: location.coordinate,
            radius: min(radius, locationManager.maximumRegionMonitoringDistance),
            identifier: Self.homeGeofenceId
        )
        region.notifyOnEntry = false
        region.notifyOnExit = true
        locationManager.startMonitoring(for: region)
        LibreLocationPlugin.log("Dropped home geofence at \(location.coordinate) radius=\(radius)m")
    }

    private func removeHomeGeofence() {
        for region in locationManager.monitoredRegions {
            if region.identifier == Self.homeGeofenceId {
                locationManager.stopMonitoring(for: region)
            }
        }
    }

    // MARK: - Deferred Updates

    private func attemptDeferredUpdates() {
        if CLLocationManager.deferredLocationUpdatesAvailable() {
            let distance = max(config.distanceFilter * 10, 100.0)
            let timeout = TimeInterval(config.intervalMs) / 1000.0
            locationManager.allowDeferredLocationUpdates(untilTraveled: distance, timeout: timeout)
        }
    }

    // MARK: - One-Shot Resolution

    private func resolveOneShot() {
        oneShotTimeout?.invalidate()
        oneShotTimeout = nil

        guard !oneShotCallbacks.isEmpty else { return }

        let result: [String: Any]
        if oneShotSamples.count > 1 {
            result = averageSamples(oneShotSamples)
        } else if let first = oneShotSamples.first {
            result = first
        } else if let cached = lastEmittedLocation {
            result = locationToMap(cached)
        } else {
            resolveOneShotWithError()
            return
        }

        for cb in oneShotCallbacks {
            cb(result)
        }
        oneShotCallbacks.removeAll()
        oneShotSamples.removeAll()
    }

    private func resolveOneShotWithError() {
        for cb in oneShotCallbacks {
            cb(["error": "NO_LOCATION"])
        }
        oneShotCallbacks.removeAll()
        oneShotSamples.removeAll()
    }

    private func averageSamples(_ samples: [[String: Any]]) -> [String: Any] {
        guard !samples.isEmpty else { return [:] }

        var lat = 0.0, lng = 0.0, alt = 0.0, acc = 0.0, spd = 0.0, hdg = 0.0
        let n = Double(samples.count)

        for s in samples {
            lat += (s["latitude"] as? Double) ?? 0
            lng += (s["longitude"] as? Double) ?? 0
            alt += (s["altitude"] as? Double) ?? 0
            acc += (s["accuracy"] as? Double) ?? 0
            spd += (s["speed"] as? Double) ?? 0
            hdg += (s["heading"] as? Double) ?? 0
        }

        return [
            "latitude": lat / n,
            "longitude": lng / n,
            "altitude": alt / n,
            "accuracy": acc / n,
            "speed": spd / n,
            "heading": hdg / n,
            "timestamp": samples.last?["timestamp"] ?? Int64(Date().timeIntervalSince1970 * 1000),
            "provider": "core_location",
            "isMoving": isMoving,
        ]
    }

    // MARK: - Permission Helpers

    private func permissionInt() -> Int {
        // Returns int matching Dart LocationPermission enum:
        // 0 = denied, 1 = deniedForever, 2 = whileInUse, 3 = always
        let status: CLAuthorizationStatus
        if #available(iOS 14.0, *) {
            status = locationManager.authorizationStatus
        } else {
            status = CLLocationManager.authorizationStatus()
        }

        switch status {
        case .notDetermined: return 0        // denied (not yet asked)
        case .denied, .restricted: return 1  // deniedForever
        case .authorizedWhenInUse: return 2
        case .authorizedAlways: return 3
        @unknown default: return 0
        }
    }

    // MARK: - Helpers

    /// Apply Kalman filter to a location if filtering is enabled.
    /// Returns a new CLLocation with smoothed coordinates, or the original if filtering is off.
    private func applyKalmanFilter(_ location: CLLocation) -> CLLocation {
        guard config.locationFilterEnabled else { return location }

        // Reset if accuracy changed dramatically (>5x)
        if let lastAcc = kalmanFilter.lastAccuracy,
           location.horizontalAccuracy > 0,
           lastAcc > 0 {
            let ratio = location.horizontalAccuracy / lastAcc
            if ratio > 5.0 || ratio < 0.2 {
                kalmanFilter.reset()
            }
        }

        kalmanFilter.process(
            lat: location.coordinate.latitude,
            lng: location.coordinate.longitude,
            accuracy: location.horizontalAccuracy,
            timestamp: location.timestamp.timeIntervalSince1970
        )

        guard let filteredLat = kalmanFilter.lat,
              let filteredLng = kalmanFilter.lng else {
            return location
        }

        return CLLocation(
            coordinate: CLLocationCoordinate2D(latitude: filteredLat, longitude: filteredLng),
            altitude: location.altitude,
            horizontalAccuracy: location.horizontalAccuracy,
            verticalAccuracy: location.verticalAccuracy,
            course: location.course,
            speed: location.speed,
            timestamp: location.timestamp
        )
    }

    func locationToMap(_ location: CLLocation) -> [String: Any] {
        var map: [String: Any] = [
            "latitude": location.coordinate.latitude,
            "longitude": location.coordinate.longitude,
            "altitude": location.altitude,
            "accuracy": location.horizontalAccuracy,
            "speed": max(0, location.speed),
            "heading": max(0, location.course),
            "timestamp": Int64(location.timestamp.timeIntervalSince1970 * 1000),
            "provider": "core_location",
            "isMoving": isMoving,
        ]

        // Battery info — UIDevice battery monitoring must be enabled (done in init)
        let device = UIDevice.current
        if device.isBatteryMonitoringEnabled {
            let level = device.batteryLevel  // 0.0–1.0, or -1.0 if unknown
            if level >= 0 {
                map["batteryLevel"] = Int(level * 100)
            }
            let charging: Bool
            switch device.batteryState {
            case .charging, .full:
                charging = true
            default:
                charging = false
            }
            map["isCharging"] = charging
        }

        return map
    }
}

// MARK: - Kalman Filter for GPS Smoothing

/// Simple 1D Kalman filter applied independently to latitude and longitude.
/// Smooths GPS jitter while preserving real movement.
final class KalmanFilter {
    private(set) var lat: Double?
    private(set) var lng: Double?
    private var variance: Double = 0
    private var lastTimestamp: TimeInterval = 0
    private(set) var lastAccuracy: Double?

    /// Process noise in m²/s — higher = trusts new readings more.
    /// 3.0 is reasonable for walking; driving can use higher.
    private let processNoise: Double = 3.0

    func process(lat: Double, lng: Double, accuracy: Double, timestamp: TimeInterval) {
        guard accuracy > 0 else { return }

        if self.lat == nil {
            // First reading
            self.lat = lat
            self.lng = lng
            self.variance = accuracy * accuracy
            self.lastTimestamp = timestamp
            self.lastAccuracy = accuracy
            return
        }

        // Add process noise based on time elapsed
        let timeDelta = max(0, timestamp - lastTimestamp)
        variance += timeDelta * processNoise

        // Kalman gain
        let measurementVariance = accuracy * accuracy
        let K = variance / (variance + measurementVariance)

        // Update estimates
        self.lat = self.lat! + K * (lat - self.lat!)
        self.lng = self.lng! + K * (lng - self.lng!)

        // Update variance
        self.variance = (1.0 - K) * variance

        self.lastTimestamp = timestamp
        self.lastAccuracy = accuracy
    }

    func reset() {
        lat = nil
        lng = nil
        variance = 0
        lastTimestamp = 0
        lastAccuracy = nil
    }
}

/// State for one "Change to Always Allow" request.
private final class AlwaysEscalation {
    var promptShown = false
    var fallback: DispatchWorkItem?
    var observers: [NSObjectProtocol] = []
}
