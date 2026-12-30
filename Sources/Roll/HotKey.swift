import Carbon.HIToolbox
import Foundation

/// System-wide shortcut. Uses the Carbon call because it needs no accessibility permission.
@MainActor final class HotKey {
    private var ref: EventHotKeyRef?
    private static var action: () -> Void = {}

    init(key: Int, modifiers: Int, action: @escaping () -> Void) {
        HotKey.action = action
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), { _, _, _ in
            MainActor.assumeIsolated { HotKey.action() }
            return noErr
        }, 1, &spec, nil, nil)
        RegisterEventHotKey(UInt32(key), UInt32(modifiers), EventHotKeyID(signature: 0x524F_4C4C, id: 1), GetApplicationEventTarget(), 0, &ref)
    }
}
