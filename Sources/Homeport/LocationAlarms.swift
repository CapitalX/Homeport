import CoreLocation
import EventKit
import Foundation
import MapKit

/// A place a reminder can fire at.
struct Place: Equatable {
    var title: String
    var latitude: Double
    var longitude: Double
    var radius: Double = LocationAlarms.defaultRadius
    var address: String?

    var json: JSONObject {
        var out: JSONObject = ["title": title, "latitude": latitude, "longitude": longitude, "radius": radius]
        if let address, !address.isEmpty { out["address"] = address }
        return out
    }
}

// MARK: - Location alarms ("when I arrive at / leave a place")

/// `{"location": ..., "proximity": "arrive"|"leave"}` alarms for reminders.
///
/// EventKit carries these as an `EKAlarm` with a `structuredLocation` and a
/// `proximity`. The reminder syncs over iCloud and the PHONE does the
/// geofencing, so this host needs no Location Services grant: all it does is
/// turn a place into coordinates and store them.
///
/// Everything here except `Places.search` is pure, so the parsing rules are
/// testable with no TCC grant and no network.
enum LocationAlarms {
    /// Metres. Reminders on iOS treats roughly 100 m as its smallest useful fence.
    static let defaultRadius: Double = 100
    static let maxRadius: Double = 100_000

    static let locationFields: Set<String> = ["title", "latitude", "longitude", "radius"]

    /// Turns place text into one place, or throws. Injected so tests never search.
    typealias Resolver = (String) throws -> Place

    static func proximity(from entry: JSONObject, at index: Int) throws -> EKAlarmProximity {
        guard let raw = entry["proximity"] else { return .enter }
        switch (raw as? String)?.lowercased() {
        case "arrive", "arriving", "enter": return .enter
        case "leave", "leaving", "depart": return .leave
        default:
            throw ToolError("alarm[\(index)]: proximity must be \"arrive\" or \"leave\".")
        }
    }

    /// `location` is either place text (resolved by `resolve`) or an object with
    /// coordinates, which is used exactly as given.
    static func place(from entry: JSONObject, at index: Int, resolve: Resolver) throws -> Place {
        if let text = entry["location"] as? String {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { throw ToolError("alarm[\(index)]: location is empty.") }
            return try resolve(trimmed)
        }
        guard let obj = entry["location"] as? JSONObject else {
            throw ToolError("alarm[\(index)]: location must be place text or "
                + "{title, latitude, longitude, radius?}.")
        }
        let unknown = obj.keys.filter { !locationFields.contains($0) }.sorted()
        guard unknown.isEmpty else {
            throw ToolError("alarm[\(index)]: unknown location field(s) \(unknown.joined(separator: ", ")). "
                + "Accepted: \(locationFields.sorted().joined(separator: ", ")).")
        }
        guard let latitude = obj.double("latitude"), let longitude = obj.double("longitude") else {
            throw ToolError("alarm[\(index)]: a location object needs numeric `latitude` and `longitude` "
                + "(or pass the place as text to have it looked up).")
        }
        guard (-90.0...90.0).contains(latitude), (-180.0...180.0).contains(longitude) else {
            throw ToolError("alarm[\(index)]: latitude must be -90...90 and longitude -180...180.")
        }
        var radius = defaultRadius
        if obj["radius"] != nil {
            guard let r = obj.double("radius"), r > 0, r <= maxRadius else {
                throw ToolError("alarm[\(index)]: radius is in metres and must be between 1 and \(Int(maxRadius)).")
            }
            radius = r
        }
        let title = obj.string("title")?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return Place(title: title.isEmpty ? "Pinned location" : title,
                     latitude: latitude, longitude: longitude, radius: radius)
    }

    static func alarm(at place: Place, proximity: EKAlarmProximity) -> EKAlarm {
        let location = EKStructuredLocation(title: place.title)
        location.geoLocation = CLLocation(latitude: place.latitude, longitude: place.longitude)
        location.radius = place.radius
        let alarm = EKAlarm()
        alarm.structuredLocation = location
        alarm.proximity = proximity
        return alarm
    }

    /// nil when the alarm is an ordinary time alarm.
    static func json(_ alarm: EKAlarm) -> JSONObject? {
        guard let location = alarm.structuredLocation else { return nil }
        var place: JSONObject = ["title": location.title ?? ""]
        if let geo = location.geoLocation {
            place["latitude"] = geo.coordinate.latitude
            place["longitude"] = geo.coordinate.longitude
        }
        place["radius"] = location.radius > 0 ? location.radius : defaultRadius
        let proximity: String
        switch alarm.proximity {
        case .enter: proximity = "arrive"
        case .leave: proximity = "leave"
        default: proximity = "none"
        }
        return ["location": place, "proximity": proximity]
    }

    /// Identity for add/remove matching; nil for a time alarm. Coordinates are
    /// rounded to about a metre so a round trip through iCloud still matches.
    static func signature(_ alarm: EKAlarm) -> String? {
        guard let location = alarm.structuredLocation else { return nil }
        let c = location.geoLocation?.coordinate
        return String(format: "loc:%d:%.5f,%.5f", alarm.proximity.rawValue, c?.latitude ?? 0, c?.longitude ?? 0)
    }
}

// MARK: - Turning place text into coordinates

enum Places {
    /// Saved places: `{"home": {"title": "Home", "latitude": .., "longitude": .., "radius": 150}}`.
    /// Personal, so it lives beside policy.json, never in the repo.
    static var fileURL: URL {
        if let override = ProcessInfo.processInfo.environment["HOMEPORT_PLACES"], !override.isEmpty {
            return URL(fileURLWithPath: override)
        }
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/homeport/places.json")
    }

    static func normalize(_ s: String) -> String {
        String(s.lowercased().unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) })
    }

    /// A missing file is an empty list. A malformed one is an error: silently
    /// ignoring it would send "home" to a map search and pin somebody else's.
    static func saved(at url: URL = fileURL) throws -> [String: Place] {
        let data: Data
        do { data = try Data(contentsOf: url) }
        catch let error as CocoaError where error.code == .fileReadNoSuchFile { return [:] }
        catch { throw ToolError("Could not read places.json: \(error.localizedDescription)") }
        guard let root = (try? JSONSerialization.jsonObject(with: data)) as? JSONObject else {
            throw ToolError("places.json is not a JSON object of name -> {title, latitude, longitude, radius?}.")
        }
        var out: [String: Place] = [:]
        for (name, value) in root {
            guard let obj = value as? JSONObject else {
                throw ToolError("places.json: \"\(name)\" must be {title?, latitude, longitude, radius?}.")
            }
            var entry: JSONObject = ["location": obj]
            if obj["title"] == nil { entry["location"] = obj.merging(["title": name]) { a, _ in a } }
            do {
                let key = normalize(name)
                guard !key.isEmpty, out[key] == nil else {
                    throw ToolError("Saved place names must be distinct after ignoring case and punctuation.")
                }
                out[key] = try LocationAlarms.place(from: entry, at: 0) { _ in
                    throw ToolError("unreachable")
                }
            } catch let error as ToolError {
                throw ToolError("places.json: \"\(name)\": "
                    + error.message.replacingOccurrences(of: "alarm[0]: ", with: ""))
            }
        }
        return out
    }

    /// Choose one place from search results, or refuse.
    ///
    /// A reminder that fires at the wrong building is worse than an error, so
    /// this only accepts a single result. Anything else returns candidates to choose
    /// from and retry with coordinates.
    static func pick(query: String, candidates: [Place]) throws -> Place {
        if candidates.isEmpty {
            throw ToolError("No place found for \"\(query)\". Add a city, or pass "
                + "location as {title, latitude, longitude}.")
        }
        if candidates.count == 1 { return candidates[0] }
        let shown = candidates.prefix(5).map { c -> String in
            let address = (c.address.map { " (\($0))" }) ?? ""
            return String(format: "{\"title\": \"%@\", \"latitude\": %.6f, \"longitude\": %.6f}%@",
                          c.title, c.latitude, c.longitude, address)
        }
        throw ToolError("\"\(query)\" matches \(candidates.count) places, so nothing was set. "
            + "Retry with one of these as `location`: " + shown.joined(separator: "; "))
    }

    static func resolve(_ text: String) throws -> Place {
        try resolve(text, at: fileURL, search: search)
    }

    static func resolve(_ text: String, at url: URL, search: (String) throws -> [Place]) throws -> Place {
        if let hit = try saved(at: url)[normalize(text)] { return hit }
        return labelled(try pick(query: text, candidates: try search(text)))
    }

    /// A searched place is titled with its address. Search is biased to where
    /// the host is and a lone result is accepted, so the name alone ("Eiffel
    /// Tower") cannot tell the caller, or the person reading the reminder on
    /// the phone, which one was pinned. EKStructuredLocation has no address
    /// field of its own, so the title is the only place it can travel.
    static func labelled(_ place: Place) -> Place {
        guard let address = place.address?.replacingOccurrences(of: "\n", with: ", "),
              !address.isEmpty, !address.contains(place.title) else {
            var out = place
            if let address = place.address, address.contains(place.title) {
                out.title = address.replacingOccurrences(of: "\n", with: ", ")
            }
            return out
        }
        var out = place
        out.title = "\(place.title), \(address)"
        return out
    }

    /// Maps work owns its lane; only plain Place values return to Reminders.
    static func search(_ text: String) throws -> [Place] {
        try BridgeQueue.maps.sync {
            let request = MKLocalSearch.Request()
            request.naturalLanguageQuery = text
            request.resultTypes = [.pointOfInterest, .address]
            let search = MKLocalSearch(request: request)
            let response: MKLocalSearch.Response = try MapsTools.waitFor("Place search") { finish in
                search.start { response, error in
                    if let response { finish(.success(response)) }
                    else { finish(.failure(error ?? ToolError("Maps returned no places."))) }
                }
            }
            return response.mapItems.map { item in
                let row = MapsTools.placeJSON(item)
                return Place(title: item.name ?? text,
                             latitude: item.placemark.coordinate.latitude,
                             longitude: item.placemark.coordinate.longitude,
                             address: row.string("address"))
            }
        }
    }
}
