import AppKit
import Carbon

/// A process-wide Carbon hotkey. Carbon registration needs no Accessibility
/// grant, unlike an NSEvent global monitor, so it works even before the user
/// has approved anything (and on both the wired and 2.4G connections).
public final class GlobalHotKey {
    public static let shared = GlobalHotKey()
    /// Posted on the main queue when the hotkey is pressed.
    public static let pressed = Notification.Name("harness-light.summon")

    private var hotKeyRef: EventHotKeyRef?
    private var handlerRef: EventHandlerRef?
    private init() {}

    /// ⌃⌥⇧D — unlikely to collide with an app shortcut.
    @discardableResult
    public func register(log: @escaping (String) -> Void) -> Bool {
        guard hotKeyRef == nil else { return true }
        var eventType = EventTypeSpec(
            eventClass: OSType(kEventClassKeyboard),
            eventKind: UInt32(kEventHotKeyPressed)
        )
        let handlerStatus = InstallEventHandler(
            GetApplicationEventTarget(),
            Self.handleEvent,
            1,
            &eventType,
            nil,
            &handlerRef
        )
        guard handlerStatus == noErr else {
            log("全局快捷键 handler 安装失败：\(handlerStatus)")
            return false
        }
        let identifier = EventHotKeyID(signature: OSType(0x484C4C54), id: 1) // 'HLLT'
        let modifiers = UInt32(controlKey | optionKey | shiftKey)
        let status = RegisterEventHotKey(
            UInt32(kVK_ANSI_D), modifiers, identifier,
            GetApplicationEventTarget(), 0, &hotKeyRef
        )
        guard status == noErr else {
            log("全局快捷键注册失败：\(status)")
            return false
        }
        log("全局快捷键 ⌃⌥⇧D 已注册")
        return true
    }

    private static let handleEvent: EventHandlerUPP = { _, _, _ in
        DispatchQueue.main.async {
            NotificationCenter.default.post(name: GlobalHotKey.pressed, object: nil)
        }
        return noErr
    }
}
