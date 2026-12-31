import Foundation
import OSLog

struct NativeRuntimeDiagnosticStatus: Sendable {
    let isReady: Bool
    let version: String
    let lastError: String?
    let userDataDirectoryExists: Bool
    let logDirectoryExists: Bool
}

private final class UserDataDirectoryWatcher: @unchecked Sendable {
    private let queue = DispatchQueue(label: "com.windwhisper.userDataWatcher", qos: .utility)
    private let lock = NSLock()
    private var source: DispatchSourceFileSystemObject?
    private var pendingReload: DispatchWorkItem?
    private let onChange: @Sendable () -> Void

    init(directory: URL, onChange: @escaping @Sendable () -> Void) {
        self.onChange = onChange
        let fd = open(directory.path, O_EVTONLY)
        guard fd >= 0 else { return }
        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fd,
            eventMask: [.write, .rename, .extend],
            queue: queue
        )
        source.setEventHandler { [weak self] in
            self?.scheduleReload()
        }
        source.setCancelHandler { [fd] in
            close(fd)
        }
        lock.lock()
        self.source = source
        lock.unlock()
        source.resume()
    }

    deinit {
        stop()
    }

    func stop() {
        lock.lock()
        let pending = pendingReload
        let src = source
        pendingReload = nil
        source = nil
        lock.unlock()
        pending?.cancel()
        src?.cancel()
    }

    private func scheduleReload() {
        let work = DispatchWorkItem { [onChange] in
            onChange()
        }
        lock.lock()
        let previous = pendingReload
        pendingReload = work
        lock.unlock()
        previous?.cancel()
        queue.asyncAfter(deadline: .now() + .milliseconds(300), execute: work)
    }
}

final class NativeRuntime: @unchecked Sendable {
    static let shared = NativeRuntime()

    private let stateLock = NSLock()
    private let logger = Logger(
        subsystem: Bundle.main.bundleIdentifier ?? InputSourceMetadata.bundleIdentifier,
        category: "NativeRuntime"
    )
    private var service: InputService?
    private var userDataWatcher: UserDataDirectoryWatcher?
    private var startupAttempted = false
    private var startupErrorDescription: String?

    private init() {}

    @discardableResult
    func start() -> Bool {
        stateLock.lock()
        defer { stateLock.unlock() }

        if service != nil {
            return true
        }
        if startupAttempted {
            return false
        }
        startupAttempted = true

        do {
            let service = try InputService(paths: .applicationDefaults())
            self.service = service
            self.userDataWatcher?.stop()
            self.userDataWatcher = UserDataDirectoryWatcher(directory: service.paths.userData) { [weak service] in
                service?.reloadUserFrequency()
            }
            ContextModelManager.shared.warmUpIfEnabled()
            let translationSettings = FengYuSettingsStore.shared.snapshot
            if translationSettings.showEnglishGloss || translationSettings.candidateTranslationEnabled {
                service.preloadTranslationGlossary()
            }
            logger.notice("windwhisper input engine is ready")
            return true
        } catch {
            startupErrorDescription = error.localizedDescription
            logger.error("windwhisper input engine startup failed: \(error.localizedDescription, privacy: .public)")
            return false
        }
    }

    func makeSession() throws -> InputSession {
        guard start() else {
            throw InputEngineError.runtime(
                code: -1,
                message: startupErrorDescription ?? "The input engine could not be started."
            )
        }

        stateLock.lock()
        let service = self.service
        stateLock.unlock()
        guard let service else {
            throw InputEngineError.runtime(code: -1, message: "The input engine is unavailable.")
        }
        let session = try service.makeSession()
        try FengYuSettingsStore.shared.snapshot.apply(to: session)
        return session
    }

    func preloadTranslationGlossaryIfNeeded() {
        let settings = FengYuSettingsStore.shared.snapshot
        guard settings.showEnglishGloss || settings.candidateTranslationEnabled else { return }
        stateLock.lock()
        let service = self.service
        stateLock.unlock()
        service?.preloadTranslationGlossary()
    }

    func refreshConfiguration(paths requestedPaths: InputServicePaths? = nil) throws {
        stateLock.lock()
        let currentPaths = service?.paths
        stateLock.unlock()

        let paths = try requestedPaths ?? currentPaths ?? .applicationDefaults()
        let refreshedService = try InputService(paths: paths)

        stateLock.lock()
        service = refreshedService
        userDataWatcher?.stop()
        userDataWatcher = UserDataDirectoryWatcher(directory: refreshedService.paths.userData) { [weak refreshedService] in
            refreshedService?.reloadUserFrequency()
        }
        startupAttempted = true
        startupErrorDescription = nil
        stateLock.unlock()
        logger.notice("windwhisper configuration refreshed")
    }

    func diagnosticStatus() -> NativeRuntimeDiagnosticStatus {
        stateLock.lock()
        let service = self.service
        let lastError = startupErrorDescription
        stateLock.unlock()

        let fileManager = FileManager.default
        return NativeRuntimeDiagnosticStatus(
            isReady: service != nil,
            version: service?.version ?? "unknown",
            lastError: lastError,
            userDataDirectoryExists: service.map {
                fileManager.fileExists(atPath: $0.paths.userData.path)
            } ?? false,
            logDirectoryExists: service.map {
                fileManager.fileExists(atPath: $0.paths.logs.path)
            } ?? false
        )
    }

    func stop() {
        stateLock.lock()
        userDataWatcher?.stop()
        userDataWatcher = nil
        service = nil
        stateLock.unlock()
        logger.notice("windwhisper input engine stopped")
    }
}
