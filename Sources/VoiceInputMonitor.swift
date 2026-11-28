import AppKit
import CoreAudio
import Darwin

struct VoiceSource: Codable, Hashable {
    enum Identifier: Codable, Hashable {
        case application(String)
        case bundle(String)
        case executable(String)
    }

    let identifier: Identifier
    let name: String

    static let doubaoBundleID = "com.bytedance.inputmethod.doubaoime"
    static let doubao = VoiceSource(identifier: .application(doubaoBundleID), name: "豆包输入法")

    static func application(at url: URL) -> VoiceSource? {
        guard url.isFileURL, url.pathExtension.lowercased() == "app", let bundle = Bundle(url: url),
              let id = bundle.bundleIdentifier, !id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        let name = ["CFBundleDisplayName", "CFBundleName"].compactMap {
            bundle.object(forInfoDictionaryKey: $0) as? String
        }.first { !$0.isEmpty } ?? url.deletingPathExtension().lastPathComponent
        return VoiceSource(identifier: .application(id), name: name)
    }
}

struct VoiceSourcePreferences {
    enum Mode: String {
        case manual, doubao
        case custom = "learned" // Also used by earlier versions for a demonstrated process.
    }

    let defaults: UserDefaults
    private static let modeKey = "voiceMode"
    private static let customSourceKey = "learnedVoiceSource"

    var mode: Mode {
        get {
            guard let stored = defaults.string(forKey: Self.modeKey) else {
                return defaults.object(forKey: "automaticallyShowForDoubao") as? Bool == false ? .manual : .doubao
            }
            guard let mode = Mode(rawValue: stored), mode != .custom || customSource != nil else { return .manual }
            return mode
        }
        nonmutating set { defaults.set(newValue.rawValue, forKey: Self.modeKey) }
    }

    var customSource: VoiceSource? {
        guard let data = defaults.data(forKey: Self.customSourceKey) else { return nil }
        return try? JSONDecoder().decode(VoiceSource.self, from: data)
    }

    var selectedSource: VoiceSource? {
        switch mode {
        case .doubao: return .doubao
        case .custom: return customSource
        case .manual: return nil
        }
    }

    func select(_ source: VoiceSource) throws {
        defaults.set(try JSONEncoder().encode(source), forKey: Self.customSourceKey)
        mode = .custom
    }
}

struct AudioProcessOwner {
    let source: VoiceSource
    private let applicationIDs: Set<String>
    private let executablePath: String?

    init?(audioBundleID: String?, runningBundleID: String?, executableURL: URL?, bundleURL: URL?, name: String?) {
        let directIDs = [audioBundleID, runningBundleID].compactMap { $0 }.filter { !$0.isEmpty }
        executablePath = executableURL?.path
        if let id = directIDs.first {
            source = VoiceSource(identifier: .bundle(id), name: name ?? id)
        } else if let executableURL {
            source = VoiceSource(identifier: .executable(executableURL.path), name: name ?? executableURL.lastPathComponent)
        } else {
            return nil
        }

        // Helpers and XPC services may have independent IDs. Only trust actual enclosing app bundles.
        var ids = Set(directIDs)
        var directory = executableURL?.resolvingSymlinksInPath().deletingLastPathComponent() ?? bundleURL?.resolvingSymlinksInPath()
        while let url = directory, url.pathComponents.count > 1 {
            if url.pathExtension.lowercased() == "app", let id = Bundle(url: url)?.bundleIdentifier, !id.isEmpty {
                ids.insert(id)
            }
            directory = url.deletingLastPathComponent()
        }
        applicationIDs = ids
    }

    func matches(_ identifier: VoiceSource.Identifier) -> Bool {
        switch identifier {
        case .application(let id): return applicationIDs.contains(id)
        case .bundle: return source.identifier == identifier
        case .executable(let path): return executablePath == path
        }
    }
}

struct VoiceLearningSession {
    private let baseline: Set<VoiceSource.Identifier>
    private var started: [VoiceSource.Identifier: VoiceSource] = [:]
    private(set) var completed: [VoiceSource.Identifier: VoiceSource] = [:]
    let deadline = ContinuousClock.now + .seconds(30)

    init(alreadyRecording: [VoiceSource]) {
        baseline = Set(alreadyRecording.map(\.identifier))
    }

    mutating func sample(_ recording: [VoiceSource]) {
        let active = Set(recording.map(\.identifier))
        for (identifier, source) in started where !active.contains(identifier) {
            completed[identifier] = source
            started.removeValue(forKey: identifier)
        }
        for source in recording where !baseline.contains(source.identifier) {
            started[source.identifier] = source
        }
    }
}

@MainActor
final class VoiceInputMonitor {
    enum State: Equatable {
        case unavailable
        case idle
        case recording
    }

    var onChange: ((State) -> Void)?
    var hasLearningSession: Bool { learning != nil }

    private let processes = AudioInputProcesses()
    private var source: VoiceSource?
    private var learning: VoiceLearningSession?
    private var lastState: State?
    private var timer: Timer?

    func watch(_ source: VoiceSource?) {
        self.source = source
        learning = nil
        lastState = nil
        sample()
        if source != nil { startSampling() }
    }

    func beginLearning() -> Bool {
        guard let recording = processes.recordingSources() else { return false }
        learning = VoiceLearningSession(alreadyRecording: recording)
        lastState = nil
        startSampling()
        return true
    }

    func endLearning() -> [VoiceSource] {
        sample()
        let completed = learning?.completed.values.sorted {
            $0.name.localizedStandardCompare($1.name) == .orderedAscending
        } ?? []
        learning = nil
        lastState = nil
        sample()
        return completed
    }

    func stop() {
        source = nil
        learning = nil
        lastState = nil
        stopSampling()
    }

    private func startSampling() {
        guard timer == nil else { return }

        let timer = Timer(timeInterval: 0.15, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.sample() }
        }
        timer.tolerance = 0.03
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    private func stopSampling() {
        timer?.invalidate()
        timer = nil
    }

    private func sample() {
        if let deadline = learning?.deadline, ContinuousClock.now < deadline {
            if let recording = processes.recordingSources() { learning?.sample(recording) }
            return
        }
        guard let source else {
            stopSampling()
            return
        }

        let state = processes.inputState(for: source)
        guard state != lastState else { return }
        lastState = state
        onChange?(state)
    }
}

@MainActor
final class AudioInputProcesses {
    private var owners: [AudioObjectID: (pid: pid_t, owner: AudioProcessOwner)] = [:]

    func inputState(for source: VoiceSource) -> VoiceInputMonitor.State {
        guard let objects = audioProcesses() else { return .unavailable }
        var foundUnavailable = false
        for object in objects {
            guard let owner = owner(of: object) else {
                if owners[object]?.owner.matches(source.identifier) == true { foundUnavailable = true }
                continue
            }
            guard owner.matches(source.identifier) else { continue }
            switch inputState(of: object) {
            case .recording: return .recording
            case .unavailable: foundUnavailable = true
            case .idle: break
            }
        }
        return foundUnavailable ? .unavailable : .idle
    }

    func recordingSources() -> [VoiceSource]? {
        guard let objects = audioProcesses() else { return nil }
        var recording: [VoiceSource.Identifier: VoiceSource] = [:]
        for object in objects {
            switch inputState(of: object) {
            case .recording:
                if let source = owner(of: object)?.source { recording[source.identifier] = source }
            case .unavailable:
                // A failed read should not count as a recorder having stopped.
                return nil
            case .idle:
                break
            }
        }
        return Array(recording.values)
    }

    private func audioProcesses() -> [AudioObjectID]? {
        let system = AudioObjectID(kAudioObjectSystemObject)
        var address = property(kAudioHardwarePropertyProcessObjectList)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(system, &address, 0, nil, &size) == noErr else { return nil }

        let stride = MemoryLayout<AudioObjectID>.stride
        var objects = [AudioObjectID](repeating: 0, count: Int(size) / stride)
        if !objects.isEmpty {
            let status = objects.withUnsafeMutableBufferPointer { buffer -> OSStatus in
                guard let base = buffer.baseAddress else { return OSStatus(kAudioHardwareUnspecifiedError) }
                return AudioObjectGetPropertyData(system, &address, 0, nil, &size, base)
            }
            guard status == noErr else { return nil }
            objects = Array(objects.prefix(Int(size) / stride))
        }

        let current = Set(objects)
        owners = owners.filter { current.contains($0.key) }
        return objects
    }

    private func inputState(of object: AudioObjectID) -> VoiceInputMonitor.State {
        var address = property(kAudioProcessPropertyIsRunningInput)
        var running: UInt32 = 0
        var size = UInt32(MemoryLayout.size(ofValue: running))
        let status = AudioObjectGetPropertyData(object, &address, 0, nil, &size, &running)
        if status == kAudioHardwareBadObjectError { return .idle }
        guard status == noErr else { return .unavailable }
        return running == 0 ? .idle : .recording
    }

    private func owner(of object: AudioObjectID) -> AudioProcessOwner? {
        var address = property(kAudioProcessPropertyPID)
        var pid: pid_t = 0
        var size = UInt32(MemoryLayout.size(ofValue: pid))
        guard AudioObjectGetPropertyData(object, &address, 0, nil, &size, &pid) == noErr, pid > 0 else { return nil }
        if let cached = owners[object], cached.pid == pid { return cached.owner }

        let app = NSRunningApplication(processIdentifier: pid)
        let owner = AudioProcessOwner(audioBundleID: bundleIdentifier(of: object), runningBundleID: app?.bundleIdentifier,
                                      executableURL: executableURL(of: pid) ?? app?.executableURL,
                                      bundleURL: app?.bundleURL, name: app?.localizedName)
        owners[object] = owner.map { (pid, $0) }
        return owner
    }

    private func executableURL(of pid: pid_t) -> URL? {
        // libproc defines PROC_PIDPATHINFO_MAXSIZE as four times MAXPATHLEN.
        var buffer = [UInt8](repeating: 0, count: 4 * Int(MAXPATHLEN))
        guard proc_pidpath(pid, &buffer, UInt32(buffer.count)) > 0 else { return nil }
        let path = String(decoding: buffer.prefix { $0 != 0 }, as: UTF8.self)
        return URL(fileURLWithPath: path)
    }

    private func bundleIdentifier(of object: AudioObjectID) -> String? {
        var address = property(kAudioProcessPropertyBundleID)
        var identifier: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout.size(ofValue: identifier))
        guard AudioObjectGetPropertyData(object, &address, 0, nil, &size, &identifier) == noErr,
              let identifier else { return nil }
        let value = identifier.takeRetainedValue() as String
        return value.isEmpty ? nil : value
    }

    private func property(_ selector: AudioObjectPropertySelector) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal,
                                   mElement: kAudioObjectPropertyElementMain)
    }
}
