import Foundation

/// Deep links to one specific note.
///
/// The id Notes hands to AppleScript (`x-coredata://<store>/ICNote/p<pk>`) is local to this
/// Mac: another device cannot open it. What Notes itself uses for widgets and Siri links is
/// `mobilenotes://showNote?identifier=<UUID>` (`notes://…` on macOS), and that UUID syncs with
/// the note through iCloud, so a link built here opens the same note on the phone.
///
/// UUIDs are read from the same private database snapshot as Notes metadata.
enum NoteLinks {
    static func identifier(forNoteId id: String) -> String? {
        NotesDatabase.shared.available()?.notes.first { $0.id == id }?.identifier
    }

    /// Adds `identifier` and `link` to a note payload when the UUID can be found.
    /// `retries` is for a note created a moment ago, which may not have reached the store yet.
    static func annotate(_ note: JSONObject, retries: Int = 0) -> JSONObject {
        guard let id = note["id"] as? String else { return note }
        var found = identifier(forNoteId: id)
        var attempt = 0
        while found == nil && attempt < retries {
            guard (try? CallDeadline.check()) != nil else { break }
            Thread.sleep(forTimeInterval: 0.4)
            attempt += 1
            found = identifier(forNoteId: id)
        }
        guard let uuid = found else { return note }
        var out = note
        out["identifier"] = uuid
        out["link"] = "mobilenotes://showNote?identifier=\(uuid)"
        return out
    }
}
