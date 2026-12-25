import CoreLocation
import Foundation
import MapKit

/// Places, addresses and travel times through MapKit. No TCC grant: searching
/// and routing need no location permission, only Apple's servers, which is why
/// these are the one family marked `openWorldHint`. Results are Apple's text,
/// not the owner's, so they are untrusted like everything else.
///
/// MapKit and CoreLocation call back on the main queue. Both transports run
/// the main queue (`dispatchMain`), and these handlers run on the maps lane,
/// so waiting here with a semaphore is safe; the wait is bounded so a dead
/// network returns an error inside the read budget.
enum MapsTools {
    static let all: [Tool] = [searchTool, geocodeTool, directionsTool]

    static let waitSeconds: TimeInterval = 12

    /// Run an asynchronous framework call and wait for it, bounded.
    static func waitFor<T>(_ what: String, hint: String = "Is the Mac online?",
                           _ start: (@escaping (Result<T, Error>) -> Void) -> Void) throws -> T {
        let done = DispatchSemaphore(value: 0)
        let box = ResultBox<T>()
        start { result in
            box.set(result)
            done.signal()
        }
        guard done.wait(timeout: .now() + waitSeconds) == .success else {
            throw ToolError("\(what) did not answer within \(Int(waitSeconds)) s. \(hint)")
        }
        return try box.get()
    }

    final class ResultBox<T> {
        private let lock = NSLock()
        private var value: Result<T, Error>?
        func set(_ v: Result<T, Error>) { lock.lock(); value = v; lock.unlock() }
        func get() throws -> T {
            lock.lock(); defer { lock.unlock() }
            guard let value else { throw ToolError("No answer.") }
            return try value.get()
        }
    }

    // MARK: - Places

    /// "lat,lng" or an address. Coordinates skip the network.
    static func coordinate(_ text: String) -> CLLocationCoordinate2D? {
        let parts = text.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
        guard parts.count == 2, let lat = Double(parts[0]), let lng = Double(parts[1]),
              abs(lat) <= 90, abs(lng) <= 180 else { return nil }
        return CLLocationCoordinate2D(latitude: lat, longitude: lng)
    }

    static func locate(_ text: String) throws -> CLLocationCoordinate2D {
        if let c = coordinate(text) { return c }
        // Kept alive for the whole wait: a geocoder released early cancels its request.
        let geocoder = CLGeocoder()
        let placemarks: [CLPlacemark] = try waitFor("Geocoding") { finish in
            geocoder.geocodeAddressString(text) { marks, error in
                if let error { finish(.failure(error)) } else { finish(.success(marks ?? [])) }
            }
        }
        guard let c = placemarks.first?.location?.coordinate else {
            throw ToolError("Could not find a place called \(text).")
        }
        return c
    }

    static func placeJSON(_ item: MKMapItem) -> JSONObject {
        var o: JSONObject = ["name": item.name ?? ""]
        let c = item.placemark.coordinate
        o["latitude"] = c.latitude
        o["longitude"] = c.longitude
        if let address = formatted(item.placemark) { o["address"] = address }
        if let phone = item.phoneNumber { o["phone"] = phone }
        if let url = item.url { o["url"] = url.absoluteString }
        if let category = item.pointOfInterestCategory?.rawValue {
            o["category"] = category.replacingOccurrences(of: "MKPOICategory", with: "")
        }
        if let tz = item.timeZone { o["timeZone"] = tz.identifier }
        return o
    }

    static func formatted(_ placemark: CLPlacemark) -> String? {
        let parts = [placemark.subThoroughfare.map { $0 + " " + (placemark.thoroughfare ?? "") } ?? placemark.thoroughfare,
                     placemark.locality, placemark.administrativeArea, placemark.postalCode, placemark.country]
            .compactMap { $0?.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        return parts.isEmpty ? nil : parts.joined(separator: ", ")
    }

    private static let searchTool = Tool(
        name: "maps_search",
        description: """
        Find places with Apple Maps: businesses, landmarks, addresses. `query` is natural language \
        ("coffee near the station", "Apple Park"). `near` biases results to a spot — "lat,lng" or an \
        address — within `radiusMeters` (default 5000). Each hit has name, address, coordinates, and \
        phone, url and category when Maps has them. Needs the Mac to be online; no permission prompt.
        """,
        inputSchema: Schema.object([
            "query": Schema.string("What to look for"),
            "near": Schema.string("Centre of the search: \"lat,lng\" or an address"),
            "radiusMeters": Schema.integer("How far around `near` to look (default 5000)"),
            "limit": Schema.integer("Max results (default 10, max 25)")
        ], required: ["query"]),
        handler: { args in
            let query = try requireString(args, "query", "what to look for")
            let request = MKLocalSearch.Request()
            request.naturalLanguageQuery = query
            if let near = args.string("near"), !near.isEmpty {
                let radius = CLLocationDistance(max(100, args.int("radiusMeters") ?? 5000))
                request.region = MKCoordinateRegion(center: try locate(near), latitudinalMeters: radius * 2,
                                                    longitudinalMeters: radius * 2)
            }
            let search = MKLocalSearch(request: request)
            let response: MKLocalSearch.Response = try waitFor("Maps search") { finish in
                search.start { response, error in
                    if let response { finish(.success(response)) }
                    else { finish(.failure(error ?? ToolError("Maps returned nothing."))) }
                }
            }
            let limit = min(max(1, args.int("limit") ?? 10), 25)
            let items = Array(response.mapItems.prefix(limit))
            var out: JSONObject = ["count": items.count, "places": items.enumerated().map { index, item -> JSONObject in
                var o = placeJSON(item)
                o["id"] = "\(index)"
                return o
            }]
            if items.isEmpty { out["message"] = "Maps found nothing for \(query)." }
            return out
        }
    )

    // MARK: - Geocoding

    private static let geocodeTool = Tool(
        name: "maps_geocode",
        description: """
        Turn an address into coordinates, or coordinates into an address. Pass `address` for the \
        former, `latitude` and `longitude` for the latter. Returns the matched address parts and the \
        time zone at that place. Needs the Mac to be online; no permission prompt.
        """,
        inputSchema: Schema.object([
            "address": Schema.string("An address or place name to locate"),
            "latitude": Schema.number("With `longitude`: the point to describe"),
            "longitude": Schema.number("With `latitude`: the point to describe")
        ]),
        handler: { args in
            let geocoder = CLGeocoder()
            let placemarks: [CLPlacemark]
            if let address = args.string("address"), !address.isEmpty {
                placemarks = try waitFor("Geocoding") { finish in
                    geocoder.geocodeAddressString(address) { marks, error in
                        if let error { finish(.failure(error)) } else { finish(.success(marks ?? [])) }
                    }
                }
            } else if let lat = args.double("latitude"), let lng = args.double("longitude") {
                placemarks = try waitFor("Reverse geocoding") { finish in
                    geocoder.reverseGeocodeLocation(CLLocation(latitude: lat, longitude: lng)) { marks, error in
                        if let error { finish(.failure(error)) } else { finish(.success(marks ?? [])) }
                    }
                }
            } else {
                throw ToolError("Pass `address`, or both `latitude` and `longitude`.")
            }
            let places = placemarks.prefix(5).map { p -> JSONObject in
                var o: JSONObject = [:]
                if let name = p.name { o["name"] = name }
                if let address = formatted(p) { o["address"] = address }
                if let c = p.location?.coordinate { o["latitude"] = c.latitude; o["longitude"] = c.longitude }
                if let v = p.locality { o["city"] = v }
                if let v = p.administrativeArea { o["region"] = v }
                if let v = p.postalCode { o["postalCode"] = v }
                if let v = p.country { o["country"] = v }
                if let v = p.isoCountryCode { o["countryCode"] = v }
                if let tz = p.timeZone { o["timeZone"] = tz.identifier }
                return o
            }
            guard !places.isEmpty else { throw ToolError("No place matched.") }
            return ["count": places.count, "places": places]
        }
    )

    // MARK: - Directions

    static func transport(_ raw: String?) throws -> MKDirectionsTransportType {
        switch (raw ?? "driving").lowercased() {
        case "driving", "car": return .automobile
        case "walking", "walk": return .walking
        case "transit": return .transit
        default: throw ToolError("`mode` must be driving, walking or transit.")
        }
    }

    private static let directionsTool = Tool(
        name: "maps_directions",
        description: """
        Travel time and route between two places: `from` and `to` as "lat,lng" or addresses, `mode` \
        driving (default), walking or transit, optional `departAt`. Returns `travelMinutes`, \
        `distanceKm`, and for driving and walking the turn-by-turn `steps`. Transit gives the estimate \
        only (Apple does not expose transit routes to apps). Pair it with calendar_query to see whether \
        the next event is reachable. Needs the Mac to be online; no permission prompt.
        """,
        inputSchema: Schema.object([
            "from": Schema.string("Start: \"lat,lng\" or an address"),
            "to": Schema.string("Destination: \"lat,lng\" or an address"),
            "mode": Schema.string("driving | walking | transit", enumValues: ["driving", "walking", "transit"]),
            "departAt": Schema.date("Leave at this time (default now)")
        ], required: ["from", "to"]),
        handler: { args in
            let from = try locate(try requireString(args, "from", "start"))
            let to = try locate(try requireString(args, "to", "destination"))
            let request = MKDirections.Request()
            request.source = MKMapItem(placemark: MKPlacemark(coordinate: from))
            request.destination = MKMapItem(placemark: MKPlacemark(coordinate: to))
            request.transportType = try transport(args.string("mode"))
            if let raw = args.string("departAt") {
                guard let date = DateParse.date(raw) else { throw ToolError("Could not parse `departAt`: \(raw).") }
                request.departureDate = date
            }
            let directions = MKDirections(request: request)
            if request.transportType == .transit {
                let eta: MKDirections.ETAResponse = try waitFor("Transit estimate") { finish in
                    directions.calculateETA { response, error in
                        if let response { finish(.success(response)) }
                        else { finish(.failure(error ?? ToolError("No transit estimate."))) }
                    }
                }
                return ["mode": "transit",
                        "travelMinutes": Int((eta.expectedTravelTime / 60).rounded()),
                        "distanceKm": (eta.distance / 100).rounded() / 10,
                        "departAt": DateParse.isoString(eta.expectedDepartureDate),
                        "arriveAt": DateParse.isoString(eta.expectedArrivalDate),
                        "note": "Transit routes are not exposed to apps; this is Apple's estimate."] as JSONObject
            }
            let response: MKDirections.Response = try waitFor("Directions") { finish in
                directions.calculate { response, error in
                    if let response { finish(.success(response)) }
                    else { finish(.failure(error ?? ToolError("No route found."))) }
                }
            }
            guard let route = response.routes.first else { throw ToolError("No route found.") }
            var out: JSONObject = [
                "mode": args.string("mode") ?? "driving",
                "name": route.name,
                "travelMinutes": Int((route.expectedTravelTime / 60).rounded()),
                "distanceKm": (route.distance / 100).rounded() / 10,
                "steps": route.steps.prefix(40).filter { !$0.instructions.isEmpty }.map { step -> JSONObject in
                    ["instruction": step.instructions, "meters": Int(step.distance)]
                }
            ]
            if !route.advisoryNotices.isEmpty { out["advisories"] = route.advisoryNotices }
            if response.routes.count > 1 {
                out["alternatives"] = response.routes.dropFirst().prefix(2).map { r -> JSONObject in
                    ["name": r.name, "travelMinutes": Int((r.expectedTravelTime / 60).rounded()),
                     "distanceKm": (r.distance / 100).rounded() / 10]
                }
            }
            return out
        }
    )
}
