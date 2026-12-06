import Foundation

/// Framework ownership shared by transport dispatch and keep-warm work.
///
/// One serial lane per domain. A slow `reminders_bulk_update` used to sit in
/// front of every calendar and contacts read because EventKit and Contacts
/// shared one queue; now a stall is confined to the family that caused it, and
/// `bridge_ping` reports which lane is occupied. Calendar and Reminders each
/// own an `EKEventStore` (`EventKitStore.shared` / `.reminders`), so neither
/// lane ever touches the other's framework objects.
enum BridgeQueue {
    static let calendar = DispatchQueue(label: "dev.homeport.bridge.calendar")
    static let reminders = DispatchQueue(label: "dev.homeport.bridge.reminders")
    static let contacts = DispatchQueue(label: "dev.homeport.bridge.contacts")
    static let messages = DispatchQueue(label: "dev.homeport.bridge.messages")
    static let voicememos = DispatchQueue(label: "dev.homeport.bridge.voicememos")
    static let shortcuts = DispatchQueue(label: "dev.homeport.bridge.shortcuts")
    static let maps = DispatchQueue(label: "dev.homeport.bridge.maps")
    static let files = DispatchQueue(label: "dev.homeport.bridge.files")
    static let appledocs = DispatchQueue(label: "dev.homeport.bridge.appledocs")
    /// A tool family added without a lane of its own still runs serially.
    static let other = DispatchQueue(label: "dev.homeport.bridge.other")

    static let notes = NotesLane()

    /// Independent background work; framework touches take their domain's lane.
    static let background = DispatchQueue(
        label: "dev.homeport.bridge.background",
        qos: .utility, attributes: .concurrent)

    /// The lane a tool runs on, by its family prefix. nil for Notes (the
    /// reservation lane) and the bridge tools (orchestration, which must not
    /// occupy a framework lane while it waits on children).
    static func lane(forTool tool: String) -> DispatchQueue? {
        switch tool.split(separator: "_").first.map(String.init) ?? "" {
        case "calendar": return calendar
        case "reminders": return reminders
        case "contacts": return contacts
        case "messages": return messages
        case "voicememos": return voicememos
        case "shortcuts": return shortcuts
        case "maps": return maps
        case "files": return files
        case "appledocs": return appledocs
        case "notes", "bridge": return nil
        default: return other
        }
    }
}
