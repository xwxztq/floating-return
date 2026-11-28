import Carbon

@MainActor
final class GlobalHotKey {
    enum Binding: UInt32 {
        case showPanel = 1, clearInput = 2

        var key: (code: UInt32, modifiers: UInt32) {
            switch self {
            case .showPanel: return (UInt32(kVK_F8), 0)
            case .clearInput: return (UInt32(kVK_Delete), UInt32(controlKey | shiftKey))
            }
        }
    }

    private static let signature: OSType = 0x46524554 // FRET
    private var handler: EventHandlerRef?
    private var registrations: [Binding: (ref: EventHotKeyRef, action: () -> Void)] = [:]

    func register(_ binding: Binding = .showPanel, _ action: @escaping () -> Void) -> Bool {
        if let existing = registrations[binding] {
            registrations[binding] = (existing.ref, action)
            return true
        }
        let eventTarget = GetApplicationEventTarget()
        guard handler != nil || installHandler(on: eventTarget) else { return false }
        let id = EventHotKeyID(signature: Self.signature, id: binding.rawValue)
        var ref: EventHotKeyRef?
        let status = RegisterEventHotKey(binding.key.code, binding.key.modifiers, id, eventTarget, OptionBits(kEventHotKeyExclusive), &ref)
        guard status == noErr, let ref else {
            removeHandlerIfUnused()
            return false
        }
        registrations[binding] = (ref, action)
        return true
    }

    private func installHandler(on eventTarget: EventTargetRef?) -> Bool {
        // Carbon permits a handler proc to register for a given event type only once on a target.
        // A held key has a single release, including when key repeat is enabled.
        var event = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyReleased))
        let result = InstallEventHandler(eventTarget, { _, event, userData in
            guard let event, let userData else { return OSStatus(eventNotHandledErr) }
            var identifier = EventHotKeyID()
            let result = GetEventParameter(event, EventParamName(kEventParamDirectObject),
                                           EventParamType(typeEventHotKeyID), nil,
                                           MemoryLayout<EventHotKeyID>.size, nil, &identifier)
            guard result == noErr else { return OSStatus(eventNotHandledErr) }
            return MainActor.assumeIsolated {
                let hotKeys = Unmanaged<GlobalHotKey>.fromOpaque(userData).takeUnretainedValue()
                guard identifier.signature == GlobalHotKey.signature, let binding = Binding(rawValue: identifier.id),
                      let registration = hotKeys.registrations[binding] else { return OSStatus(eventNotHandledErr) }
                registration.action()
                return noErr
            }
        }, 1, &event, Unmanaged.passUnretained(self).toOpaque(), &handler)
        return result == noErr
    }

    func unregister(_ binding: Binding) {
        if let registration = registrations.removeValue(forKey: binding) { UnregisterEventHotKey(registration.ref) }
        removeHandlerIfUnused()
    }

    func unregister() {
        for registration in registrations.values { UnregisterEventHotKey(registration.ref) }
        registrations.removeAll()
        removeHandlerIfUnused()
    }

    private func removeHandlerIfUnused() {
        guard registrations.isEmpty, let handler else { return }
        RemoveEventHandler(handler)
        self.handler = nil
    }
}
