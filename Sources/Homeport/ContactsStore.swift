import Contacts
import Foundation

/// Owns the shared CNContactStore and its permission handling. Contacts is a
/// separate TCC domain from EventKit ("AddressBook"), but the disclaim shim in
/// main.swift makes this binary the responsible process for it too, so the
/// grant is durable across MCP hosts.
final class ContactsStore {
    static let shared = ContactsStore()
    let store = CNContactStore()

    private let now: () -> Date
    private let loadContacts: (CNContactStore) throws -> [CNContact]

    init(now: @escaping () -> Date, loadContacts: @escaping (CNContactStore) throws -> [CNContact]) {
        self.now = now
        self.loadContacts = loadContacts
    }

    private convenience init() {
        self.init(now: Date.init, loadContacts: { store in
            var all: [CNContact] = []
            let request = CNContactFetchRequest(keysToFetch: ContactsStore.keys)
            request.sortOrder = .givenName
            try store.enumerateContacts(with: request) { contact, _ in all.append(contact) }
            return all
        })
        // Contacts posts this for every change, this process's own included.
        // `queue: nil`: the daemon's main thread runs no run loop,
        // so a main-queue delivery would never arrive.
        NotificationCenter.default.addObserver(forName: .CNContactStoreDidChange, object: nil, queue: nil) {
            [weak self] _ in self?.externalChange()
        }
    }

    // MARK: - The address book, cached

    private let cacheLock = NSLock()
    private var cachedContacts: [CNContact]?
    private var cacheExpiresAt = Date.distantPast
    private var cacheGeneration = 0
    /// Contacts reports this server's own writes back as a change. Those were
    /// already patched into the cache, so a notification inside this window is
    /// taken as the echo rather than a reason to re-enumerate everything.
    private var ownWriteUntil = Date.distantPast
    static let ownWriteEcho: TimeInterval = 2
    /// The backstop for a change notification that never arrives: a stale read
    /// costs at most ten minutes, and never follows a write made here.
    static let cacheTTL: TimeInterval = 600

    /// Every contact, with `keys`, sorted by given name.
    ///
    /// Enumerating the whole address book is the slow part of every Contacts
    /// read -- `contacts_query` has to see phones and emails, which the name
    /// predicate cannot -- and a model that asks three questions in a row used
    /// to enumerate it three times. Cached until Contacts reports a change
    /// or ten minutes pass; this server's own writes patch the cache.
    func allContacts() throws -> [CNContact] {
        cacheLock.lock()
        if let cachedContacts, now() < cacheExpiresAt {
            cacheLock.unlock()
            return cachedContacts
        }
        let generation = cacheGeneration
        cacheLock.unlock()

        let all = try loadContacts(store)

        cacheLock.lock()
        // A notification or local write during enumeration must not be overwritten.
        if generation == cacheGeneration {
            cachedContacts = all
            cacheExpiresAt = now().addingTimeInterval(Self.cacheTTL)
        }
        cacheLock.unlock()
        return all
    }

    /// Drop the cache: a change we cannot describe (a merge, or one Contacts
    /// reported from elsewhere).
    func invalidateContacts() {
        cacheLock.lock(); defer { cacheLock.unlock() }
        cacheGeneration += 1
        cachedContacts = nil
    }

    func externalChange() {
        cacheLock.lock(); defer { cacheLock.unlock() }
        cacheGeneration += 1
        if now() < ownWriteUntil {
            // A notification may also include another device's change: defer, never discard it.
            cacheExpiresAt = min(cacheExpiresAt, ownWriteUntil)
        } else {
            cachedContacts = nil
        }
    }

    /// Patch one of this server's own writes into the cache instead of
    /// re-enumerating the whole address book for it. A concurrent change from
    /// another device inside the echo window is picked up when the window ends.
    func recordLocalWrite(updated: CNContact? = nil, deletedId: String? = nil) {
        cacheLock.lock(); defer { cacheLock.unlock() }
        cacheGeneration += 1
        ownWriteUntil = now().addingTimeInterval(Self.ownWriteEcho)
        guard var all = cachedContacts else { return }
        if let deletedId { all.removeAll { $0.identifier == deletedId } }
        if let updated {
            let fresh = updated.copy() as? CNContact ?? updated
            if let index = all.firstIndex(where: { $0.identifier == fresh.identifier }) {
                all[index] = fresh
            } else {
                all.append(fresh)
                all.sort { $0.givenName.localizedCaseInsensitiveCompare($1.givenName) == .orderedAscending }
            }
        }
        cachedContacts = all
    }

    /// Keys we fetch/read. Deliberately excludes `CNContactNoteKey`, which
    /// requires the special `com.apple.developer.contacts.notes` entitlement and
    /// throws if requested without it.
    static let keys: [CNKeyDescriptor] = {
        var k: [CNKeyDescriptor] = [
            CNContactIdentifierKey,
            CNContactGivenNameKey,
            CNContactMiddleNameKey,
            CNContactFamilyNameKey,
            CNContactNamePrefixKey,
            CNContactNameSuffixKey,
            CNContactNicknameKey,
            CNContactOrganizationNameKey,
            CNContactDepartmentNameKey,
            CNContactJobTitleKey,
            CNContactPhoneNumbersKey,
            CNContactEmailAddressesKey,
            CNContactPostalAddressesKey,
            CNContactUrlAddressesKey,
            CNContactBirthdayKey
        ].map { $0 as CNKeyDescriptor }
        k.append(CNContactFormatter.descriptorForRequiredKeys(for: .fullName))
        return k
    }()

    /// Ensure access, requesting it if needed. Mirrors the EventKit re-check
    /// pattern: never trust a single callback; re-read the authoritative status.
    func ensureAccess() throws {
        if CNContactStore.authorizationStatus(for: .contacts) == .authorized { return }

        let semaphore = DispatchSemaphore(value: 0)
        var callbackGranted = false
        var callbackError: Error?
        store.requestAccess(for: .contacts) { granted, error in
            callbackGranted = granted
            callbackError = error
            semaphore.signal()
        }
        _ = semaphore.wait(timeout: .now() + 60)

        // Authoritative re-check (same defensive pattern as EventKit).
        if CNContactStore.authorizationStatus(for: .contacts) == .authorized { return }
        if callbackGranted && callbackError == nil { return }

        throw ToolError("""
        Contacts access is not granted. Grant it in System Settings ▸ Privacy & Security ▸ Contacts \
        and enable "Homeport". If it is missing or stuck, reset and retry: \
        `tccutil reset AddressBook` then trigger this tool again.
        """)
    }

    func contact(byId id: String) throws -> CNContact {
        do {
            return try store.unifiedContact(withIdentifier: id, keysToFetch: ContactsStore.keys)
        } catch {
            throw ToolError("Contact not found for id: \(id)")
        }
    }
}
