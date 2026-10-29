import Foundation

/// Framework ownership shared by transport dispatch and the background observer.
enum BridgeQueue {
    /// Serialises EventKit / Contacts access; Notes never runs here.
    static let eventKit = DispatchQueue(label: "dev.homeport.bridge.dispatch")

    static let notes = NotesLane()

    /// Independent background work; framework touches take their domain's lane.
    static let background = DispatchQueue(
        label: "dev.homeport.bridge.background",
        qos: .utility, attributes: .concurrent)
}
