import XCTest
import SQLite3
import zlib
@testable import Homeport

final class NotesDatabaseTests: XCTestCase {
    private let uuid = "11111111-2222-3333-4444-555555555555"
    private func id(_ pk: Int) -> String { "x-coredata://\(uuid)/ICNote/p\(pk)" }

    private final class Fixture {
        let directory: URL
        let url: URL
        let db: OpaquePointer
        // Column names and types only from the macOS 27 schema; all rows below are synthetic.
        private static let macOS27Schema = """
            CREATE TABLE ZICCLOUDSYNCINGOBJECT (
                Z_PK INTEGER, Z_ENT INTEGER, Z_OPT INTEGER,
                ZCRYPTOITERATIONCOUNT INTEGER, ZHASMISSINGKEYCHAINITEM INTEGER, ZISPASSWORDPROTECTED INTEGER,
                ZISRECOVERINGFROMTRASH INTEGER, ZISSHAREDIRTY INTEGER, ZMARKEDFORDELETION INTEGER,
                ZMINIMUMSUPPORTEDNOTESVERSION INTEGER, ZNEEDSINITIALFETCHFROMCLOUD INTEGER, ZNEEDSTOBEFETCHEDFROMCLOUD INTEGER,
                ZNEEDSTOFETCHUSERSPECIFICRECORDASSETS INTEGER, ZNEEDSTOSAVEUSERSPECIFICRECORD INTEGER, ZNEEDSTOUPDATEUSERSPECIFICRECORDREFERENCEACTIONS INTEGER,
                ZCLOUDSTATE INTEGER, ZINVITATION INTEGER, ZLOCKEDNOTESMODE INTEGER,
                ZSUPPORTSV1NEO INTEGER, ZACCOUNT INTEGER, ZCHECKEDFORLOCATION INTEGER,
                ZDIDRUNPAPERFORMDETECTION INTEGER, ZFILESIZE INTEGER, ZHANDWRITINGSUMMARYVERSION INTEGER,
                ZHASMARKUPDATA INTEGER, ZHASPAPERFORM INTEGER, ZIMAGECLASSIFICATIONSUMMARYVERSION INTEGER,
                ZIMAGEFILTERTYPE INTEGER, ZNEEDSINITIALRELATIONSHIPSETUP INTEGER, ZNEEDSTRANSCRIPTION INTEGER,
                ZOCRSUMMARYVERSION INTEGER, ZORIENTATION INTEGER, ZSECTION INTEGER,
                ZURLEXPIRED INTEGER, ZACCOUNT1 INTEGER, ZLOCATION INTEGER,
                ZMEDIA INTEGER, ZNOTE INTEGER, ZNOTEUSINGTITLEFORNOTETITLE INTEGER,
                ZPARENTATTACHMENT INTEGER, ZAPPEARANCETYPE INTEGER, ZSCALEWHENDRAWING INTEGER,
                ZVERSION INTEGER, ZVERSIONOUTOFDATE INTEGER, ZATTACHMENT INTEGER,
                ZSTATE INTEGER, ZACCOUNT2 INTEGER, ZACCOUNT3 INTEGER,
                ZMENTIONNOTIFICATIONATTEMPTCOUNT INTEGER, ZMENTIONNOTIFICATIONSTATE INTEGER, ZACCOUNT4 INTEGER,
                ZNOTE1 INTEGER, ZPARENTATTACHMENT1 INTEGER, ZTYPE INTEGER,
                ZACCOUNT5 INTEGER, ZACCOUNT6 INTEGER, ZATTACHMENT1 INTEGER,
                ZATTACHMENTVIEWTYPE INTEGER, ZHASCHECKLIST INTEGER, ZHASCHECKLISTINPROGRESS INTEGER,
                ZHASEMPHASIS INTEGER, ZHASSYSTEMTEXTATTACHMENTS INTEGER, ZISPINNED INTEGER,
                ZISSYSTEMPAPER INTEGER, ZLEGACYNOTEWASPLAINTEXT INTEGER, ZNOTEHASCHANGES INTEGER,
                ZPAPERSTYLETYPE INTEGER, ZPREFERREDBACKGROUNDTYPE INTEGER, ZACCOUNT7 INTEGER,
                ZFOLDER INTEGER, ZNOTEDATA INTEGER, ZTITLESOURCEATTACHMENT INTEGER,
                ZDATEHEADERSTYPE INTEGER, ZSORTORDER INTEGER, ZOWNER INTEGER,
                ZACCOUNTTYPE INTEGER, ZDIDCHOOSETOMIGRATE INTEGER, ZDIDFINISHMIGRATION INTEGER,
                ZDIDMIGRATEONMAC INTEGER, ZSERVERSIDEUPDATETASKFAILURECOUNT INTEGER, ZSTOREDATASEPARATELY INTEGER,
                ZACCOUNTDATA INTEGER, ZCUSTOMNOTESORTTYPEVALUE INTEGER, ZFOLDERTYPE INTEGER,
                ZIMPORTEDFROMLEGACY INTEGER, ZACCOUNT8 INTEGER, ZPARENT INTEGER,
                ZCREATIONDATE TIMESTAMP, ZCROPPINGQUADBOTTOMLEFTX FLOAT, ZCROPPINGQUADBOTTOMLEFTY FLOAT,
                ZCROPPINGQUADBOTTOMRIGHTX FLOAT, ZCROPPINGQUADBOTTOMRIGHTY FLOAT, ZCROPPINGQUADTOPLEFTX FLOAT,
                ZCROPPINGQUADTOPLEFTY FLOAT, ZCROPPINGQUADTOPRIGHTX FLOAT, ZCROPPINGQUADTOPRIGHTY FLOAT,
                ZDURATION FLOAT, ZMODIFICATIONDATE TIMESTAMP, ZORIGINX FLOAT,
                ZORIGINY FLOAT, ZPREVIEWUPDATEDATE TIMESTAMP, ZSIZEHEIGHT FLOAT,
                ZSIZEWIDTH FLOAT, ZHEIGHT FLOAT, ZMODIFIEDDATE TIMESTAMP,
                ZSCALE FLOAT, ZWIDTH FLOAT, ZSTATEMODIFICATIONDATE TIMESTAMP,
                ZCREATIONDATE1 TIMESTAMP, ZCREATIONDATE2 TIMESTAMP, ZMODIFICATIONDATEATIMPORT TIMESTAMP,
                ZCREATIONDATE3 TIMESTAMP, ZFOLDERMODIFICATIONDATE TIMESTAMP, ZLASTACTIVITYRECENTUPDATESVIEWEDDATE TIMESTAMP,
                ZLASTACTIVITYSUMMARYVIEWEDDATE TIMESTAMP, ZLASTATTRIBUTIONSVIEWEDDATE TIMESTAMP, ZLASTNOTIFIEDDATE TIMESTAMP,
                ZLASTOPENEDDATE TIMESTAMP, ZLASTVIEWEDMODIFICATIONDATE TIMESTAMP, ZLEGACYMODIFICATIONDATEATIMPORT TIMESTAMP,
                ZMODIFICATIONDATE1 TIMESTAMP, ZLASTSYNCDATE TIMESTAMP, ZCUSTOMNOTESORTTYPEMODIFICATIONDATE TIMESTAMP,
                ZDATEFORLASTTITLEMODIFICATION TIMESTAMP, ZPARENTMODIFICATIONDATE TIMESTAMP, ZIDENTIFIER VARCHAR,
                ZPASSWORDHINT VARCHAR, ZZONEOWNERNAME VARCHAR, ZADDITIONALINDEXABLETEXT VARCHAR,
                ZFALLBACKIMAGEGENERATION VARCHAR, ZFALLBACKPDFGENERATION VARCHAR, ZFALLBACKSUBTITLEIOS VARCHAR,
                ZFALLBACKSUBTITLEMAC VARCHAR, ZFALLBACKTITLE VARCHAR, ZHANDWRITINGSUMMARY VARCHAR,
                ZIMAGECLASSIFICATIONSUMMARY VARCHAR, ZOCRSUMMARY VARCHAR, ZPAPERBUNDLEGENERATION VARCHAR,
                ZREMOTEFILEURLSTRING VARCHAR, ZSUMMARY VARCHAR, ZTITLE VARCHAR,
                ZTYPEUTI VARCHAR, ZURLSTRING VARCHAR, ZUSERTITLE VARCHAR,
                ZGENERATION VARCHAR, ZDEVICEIDENTIFIER VARCHAR, ZDISPLAYTEXT VARCHAR,
                ZSTANDARDIZEDCONTENT VARCHAR, ZALTTEXT VARCHAR, ZTOKENCONTENTIDENTIFIER VARCHAR,
                ZTYPEUTI1 VARCHAR, ZCONTENTHASHATIMPORT VARCHAR, ZFILENAME VARCHAR,
                ZGENERATION1 VARCHAR, ZHOSTAPPLICATIONIDENTIFIER VARCHAR, ZLEGACYCONTENTHASHATIMPORT VARCHAR,
                ZLEGACYIMPORTDEVICEIDENTIFIER VARCHAR, ZLEGACYMANAGEDOBJECTIDURIREPRESENTATION VARCHAR, ZSELECTEDINKCOLORSTRING VARCHAR,
                ZSELECTEDINKIDENTIFIER VARCHAR, ZSNIPPET VARCHAR, ZTHUMBNAILATTACHMENTIDENTIFIER VARCHAR,
                ZTITLE1 VARCHAR, ZWIDGETSNIPPET VARCHAR, ZACCOUNTNAMEFORACCOUNTLISTSORTING VARCHAR,
                ZNESTEDTITLEFORSORTING VARCHAR, ZNAME VARCHAR, ZSERVERSIDEUPDATETASKLASTATTEMPTEDBUILD VARCHAR,
                ZSERVERSIDEUPDATETASKLASTATTEMPTEDVERSION VARCHAR, ZSERVERSIDEUPDATETASKLASTCOMPLETEDBUILD VARCHAR, ZSERVERSIDEUPDATETASKLASTCOMPLETEDVERSION VARCHAR,
                ZUSERRECORDNAME VARCHAR, ZSMARTFOLDERQUERYJSON VARCHAR, ZTITLE2 VARCHAR,
                ZATTRIBUTEDSNIPPET BLOB, ZATTRIBUTEDTITLE BLOB, ZREPLICAIDTOBUNDLEIDENTIFIER BLOB,
                ZACTIVITYEVENTSDATA BLOB, ZASSETCRYPTOINITIALIZATIONVECTOR BLOB, ZASSETCRYPTOTAG BLOB,
                ZCRYPTOINITIALIZATIONVECTOR BLOB, ZCRYPTOSALT BLOB, ZCRYPTOTAG BLOB,
                ZCRYPTOWRAPPEDKEY BLOB, ZENCRYPTEDVALUESJSON BLOB, ZREPLICAIDTONOTESVERSIONDATA BLOB,
                ZSERVERRECORDDATA BLOB, ZSERVERSHAREDATA BLOB, ZUNAPPLIEDENCRYPTEDRECORDDATA BLOB,
                ZUSERSPECIFICSERVERRECORDDATA BLOB, ZCRYPTOPASSPHRASEVERIFIER BLOB, ZMERGEABLEDATA BLOB,
                ZFALLBACKIMAGECRYPTOINITIALIZATIONVECTOR BLOB, ZFALLBACKIMAGECRYPTOTAG BLOB, ZFALLBACKPDFCRYPTOINITIALIZATIONVECTOR BLOB,
                ZFALLBACKPDFCRYPTOTAG BLOB, ZLINKPRESENTATIONARCHIVEDMETADATA BLOB, ZMARKUPMODELDATA BLOB,
                ZMERGEABLEDATA1 BLOB, ZMERGEABLEPREFERREDVIEWSIZE BLOB, ZMETADATADATA BLOB,
                ZSYNAPSEDATA BLOB, ZTEMPORARYTRANSCRIPTDATA BLOB, ZCRYPTOMETADATAINITIALIZATIONVECTOR BLOB,
                ZCRYPTOMETADATATAG BLOB, ZENCRYPTEDMETADATA BLOB, ZMETADATA BLOB,
                ZLASTNOTIFIEDTIMESTAMPDATA BLOB, ZLASTVIEWEDTIMESTAMPDATA BLOB, ZOUTLINESTATEDATA BLOB,
                ZREPLICAIDTOUSERIDDICTDATA BLOB, ZCRYPTOVERIFIER BLOB, ZSERVERSIDEUPDATETASKCONTINUATIONTOKEN BLOB,
                ZMERGEABLEDATA2 BLOB, ZORIGINALCLOUDIDENTIFIER VARCHAR);
            CREATE TABLE ZICNOTEDATA (
                Z_PK INTEGER, Z_ENT INTEGER, Z_OPT INTEGER,
                ZNOTE INTEGER, ZCRYPTOINITIALIZATIONVECTOR BLOB, ZCRYPTOTAG BLOB,
                ZDATA BLOB);
            CREATE TABLE Z_PRIMARYKEY (
                Z_ENT INTEGER, Z_NAME VARCHAR, Z_SUPER INTEGER,
                Z_MAX INTEGER);
            """

        init(macOS27: Bool = false) throws {
            directory = FileManager.default.temporaryDirectory.appendingPathComponent("notes-test-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            url = directory.appendingPathComponent("NoteStore.sqlite")
            var handle: OpaquePointer?
            guard sqlite3_open(url.path, &handle) == SQLITE_OK, let handle else { throw ToolError("fixture open") }
            db = handle
            try sql("""
                PRAGMA journal_mode=WAL;
                PRAGMA wal_autocheckpoint=0;
                CREATE TABLE Z_METADATA (Z_UUID TEXT);
                INSERT INTO Z_METADATA VALUES ('11111111-2222-3333-4444-555555555555');
                """)
            try sql(macOS27 ? Self.macOS27Schema : """
                CREATE TABLE Z_PRIMARYKEY (Z_ENT INTEGER, Z_NAME TEXT);
                CREATE TABLE ZICCLOUDSYNCINGOBJECT (
                    Z_PK INTEGER PRIMARY KEY, Z_ENT INTEGER, ZNAME TEXT, ZTITLE1 TEXT, ZTITLE2 TEXT,
                    ZOWNER INTEGER, ZPARENT INTEGER, ZFOLDER INTEGER, ZFOLDERTYPE INTEGER,
                    ZMARKEDFORDELETION INTEGER, ZISHIDDENNOTECONTAINER INTEGER, ZIDENTIFIER TEXT,
                    ZISPASSWORDPROTECTED INTEGER, ZMODIFICATIONDATE1 REAL, ZSNIPPET TEXT);
                CREATE TABLE ZICNOTEDATA (Z_PK INTEGER PRIMARY KEY, ZNOTE INTEGER, ZDATA BLOB);
                """)
            try sql("""
                INSERT INTO Z_PRIMARYKEY (Z_ENT,Z_NAME) VALUES (17,'ICAccount'),(42,'ICFolder'),(91,'ICNote'),(99,'ICShare');
                INSERT INTO ZICCLOUDSYNCINGOBJECT (Z_PK,Z_ENT,ZNAME) VALUES (1,17,'Cloud'),(2,17,'Local');
                INSERT INTO ZICCLOUDSYNCINGOBJECT (Z_PK,Z_ENT,ZTITLE2,ZOWNER,ZPARENT,ZFOLDERTYPE)
                    VALUES (10,42,'Ideas',1,NULL,0),(11,42,'Drafts',1,10,0),
                           (12,42,'Private',1,NULL,0),(13,42,'Ideas',2,NULL,0),
                           (14,42,'Trash',1,NULL,1),(15,42,'Hidden',1,NULL,0),
                           (16,42,'Orphan',NULL,NULL,0),(17,42,'Cycle',1,17,0),
                           (18,42,'Child of trash',1,14,0),(19,42,'Child without owner',NULL,10,0);
                INSERT INTO ZICCLOUDSYNCINGOBJECT (Z_PK,Z_ENT,ZTITLE2,ZOWNER,ZMARKEDFORDELETION)
                    VALUES (20,42,'Deleted folder',1,1);
                """)
            if !macOS27 {
                try sql("UPDATE ZICCLOUDSYNCINGOBJECT SET ZISHIDDENNOTECONTAINER=CASE WHEN Z_PK=15 THEN 1 ELSE 0 END WHERE Z_ENT=42 AND Z_PK!=20")
            }
        }
        deinit { sqlite3_close(db); try? FileManager.default.removeItem(at: directory) }
        func sql(_ value: String) throws {
            guard sqlite3_exec(db, value, nil, nil, nil) == SQLITE_OK else {
                throw ToolError("fixture SQL: \(String(cString: sqlite3_errmsg(db)))")
            }
        }
        func note(_ pk: Int, folder: Int?, text: String = "A note\nHello 🌿", title: String = "A note",
                  deleted: Bool = false, locked: Bool = false, entity: Int = 91, corrupt: Bool = false) throws {
            let data = corrupt ? Data([0xff, 0x01]) : try NotesDatabaseTests.gzip(NotesDatabaseTests.protobuf(text))
            let hex = data.map { String(format: "%02x", $0) }.joined()
            let escaped = title.replacingOccurrences(of: "'", with: "''")
            try sql("""
                INSERT INTO ZICCLOUDSYNCINGOBJECT
                    (Z_PK,Z_ENT,ZTITLE1,ZFOLDER,ZMODIFICATIONDATE1,ZMARKEDFORDELETION,ZISPASSWORDPROTECTED,ZSNIPPET)
                    VALUES (\(pk),\(entity),'\(escaped)',\(folder.map(String.init) ?? "NULL"),123,\(deleted ? 1 : 0),\(locked ? 1 : 0),'Cached snippet');
                INSERT INTO ZICNOTEDATA (Z_PK,ZNOTE,ZDATA) VALUES (\(pk),\(pk),X'\(hex)');
                """)
        }
    }

    private static func field(_ number: UInt8, _ bytes: Data) -> Data {
        var out = Data([number << 3 | 2])
        var count = bytes.count
        repeat { out.append(UInt8(count & 127) | (count > 127 ? 128 : 0)); count >>= 7 } while count > 0
        out.append(bytes)
        return out
    }
    private static func protobuf(_ text: String) -> Data {
        field(2, Data([0x10, 0x01]) + field(3, field(2, Data(text.utf8))))
    }
    private static func gzip(_ input: Data) throws -> Data {
        var stream = z_stream()
        guard deflateInit2_(&stream, Z_DEFAULT_COMPRESSION, Z_DEFLATED, 15 + 16, 8, Z_DEFAULT_STRATEGY,
                           ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK else { throw ToolError("gzip fixture") }
        defer { deflateEnd(&stream) }
        var output = Data(count: Int(compressBound(uLong(input.count))) + 32)
        let status = input.withUnsafeBytes { source in
            output.withUnsafeMutableBytes { destination in
                stream.next_in = UnsafeMutablePointer(mutating: source.bindMemory(to: Bytef.self).baseAddress)
                stream.avail_in = uInt(source.count)
                stream.next_out = destination.bindMemory(to: Bytef.self).baseAddress
                stream.avail_out = uInt(destination.count)
                return deflate(&stream, Z_FINISH)
            }
        }
        guard status == Z_STREAM_END else { throw ToolError("gzip fixture output") }
        output.count = Int(stream.total_out)
        return output
    }

    func testMapsVisibleRowsPathsIdsCountsAndDates() throws {
        let fixture = try Fixture()
        try fixture.note(100, folder: 10)
        try fixture.note(101, folder: 11, title: "Quotes ' \" and\nseparators\u{1f}")
        for (pk, folder) in [(102,14),(103,15),(104,16),(105,17),(106,18),(107,20)] {
            try fixture.note(pk, folder: folder)
        }
        try fixture.note(108, folder: 10, deleted: true)
        try fixture.note(109, folder: nil)
        try fixture.note(110, folder: 10, entity: 99)
        let result = try NotesDatabase(source: fixture.url).snapshot()
        XCTAssertEqual(result.notes.map(\.id), [id(100), id(101)])
        XCTAssertEqual(Set(result.folders.map(\.name)), ["Ideas", "Drafts", "Private", "Child without owner"])
        let draft = try result.resolveFolder("Ideas/Drafts", account: "Cloud")
        XCTAssertEqual(draft.id, "x-coredata://\(uuid)/ICFolder/p11")
        XCTAssertEqual(draft.path, "Ideas/Drafts")
        XCTAssertEqual(result.notes[1].title, "Quotes ' \" and\nseparators\u{1f}")
        XCTAssertEqual(result.notes[0].modified, "2001-01-01T00:02:03Z")
        XCTAssertEqual(result.notes[0].text, "A note\nHello 🌿")
        XCTAssertEqual(result.folderMetadata.first { $0.string("id") == draft.id }?.int("noteCount"), 1)
        XCTAssertEqual(result.folderMetadata.first { $0.string("folder") == "Private" }?.int("noteCount"), 0)
        XCTAssertThrowsError(try result.resolveFolder("Ideas", account: nil))
        XCTAssertEqual(try result.resolveFolder("Ideas", account: "Local").account.name, "Local")
        XCTAssertThrowsError(try result.resolveFolder("missing", account: nil))
    }

    func testWALRefreshCacheAndSourceIsUntouched() throws {
        let fixture = try Fixture()
        try fixture.note(100, folder: 10)
        let store = NotesDatabase(source: fixture.url)
        let sourceBytes = try Data(contentsOf: fixture.url)
        let wal = URL(fileURLWithPath: fixture.url.path + "-wal")
        let walBytes = try Data(contentsOf: wal)
        XCTAssertEqual(try store.snapshot().notes.count, 1)
        for _ in 0..<10 { XCTAssertEqual(try store.snapshot().notes.count, 1) }
        XCTAssertEqual(try Data(contentsOf: fixture.url), sourceBytes)
        XCTAssertEqual(try Data(contentsOf: wal), walBytes)
        try fixture.note(101, folder: 11)
        XCTAssertEqual(try store.snapshot().notes.count, 2, "WAL changed without a checkpoint")
        try fixture.sql("PRAGMA wal_checkpoint(TRUNCATE)")
        XCTAssertEqual(try store.snapshot().notes.count, 2)
        store.invalidate()
        XCTAssertEqual(try store.snapshot().notes.count, 2)
        try FileManager.default.removeItem(at: fixture.url)
        XCTAssertThrowsError(try store.snapshot(), "Never serve cached private data when access is lost")
        XCTAssertNil(store.available())
    }

    func testUnknownSchemaFallsBackInsteadOfReturningEmptySuccess() throws {
        let fixture = try Fixture()
        try fixture.sql("ALTER TABLE ZICCLOUDSYNCINGOBJECT RENAME COLUMN ZMARKEDFORDELETION TO UNKNOWN")
        let store = NotesDatabase(source: fixture.url)
        XCTAssertThrowsError(try store.snapshot())
        XCTAssertNil(store.available())
    }

    func testMissingVisibilityColumnsRejectSnapshotAndCachedData() throws {
        let fixture = try Fixture()
        try fixture.note(100, folder: 10)
        try fixture.note(101, folder: 15)
        let store = NotesDatabase(source: fixture.url)
        XCTAssertEqual(try store.snapshot().notes.map(\.id), [id(100)])

        try fixture.sql("""
            ALTER TABLE ZICCLOUDSYNCINGOBJECT DROP COLUMN ZISHIDDENNOTECONTAINER;
            ALTER TABLE ZICCLOUDSYNCINGOBJECT DROP COLUMN ZFOLDERTYPE;
            ALTER TABLE ZICCLOUDSYNCINGOBJECT ADD COLUMN ZSMARTFOLDERQUERYJSON TEXT;
            """)
        XCTAssertThrowsError(try store.snapshot()) { error in
            XCTAssertTrue(String(describing: error).contains("ZFOLDERTYPE"))
        }
        XCTAssertNil(store.available(), "Unknown visibility must not return folders, notes or cached data")
        XCTAssertNil(NotesDatabase(source: fixture.url).available(), "A fresh reader must also refuse the schema")
    }

    func testMacOS27SnapshotAllowsOnlyOrdinaryFoldersAndPreservesNoteGuard() throws {
        let fixture = try Fixture(macOS27: true)
        try fixture.sql("""
            UPDATE ZICCLOUDSYNCINGOBJECT SET ZSMARTFOLDERQUERYJSON='{}' WHERE Z_PK=15;
            UPDATE ZICCLOUDSYNCINGOBJECT SET ZFOLDERTYPE=0 WHERE Z_PK=20;
            INSERT INTO ZICCLOUDSYNCINGOBJECT (Z_PK,Z_ENT,ZTITLE2,ZOWNER,ZPARENT,ZFOLDERTYPE,ZIDENTIFIER)
                VALUES (21,42,'Unknown type',1,NULL,2,NULL),
                       (22,42,'Missing type',1,NULL,NULL,NULL),
                       (23,42,'Negative type',1,NULL,-1,NULL),
                       (24,42,'Trash identifier',1,NULL,0,'TrashFolder-fixture'),
                       (25,42,'Smart child',1,15,0,NULL),
                       (26,42,'Unknown child',1,21,0,NULL),
                       (27,42,'Deleted child',1,20,0,NULL);
            """)
        for folder in 10...27 { try fixture.note(100 + folder, folder: folder) }
        try fixture.note(200, folder: 10, deleted: true)
        try fixture.note(201, folder: 10, locked: true)
        var logs: [String] = []
        let snapshot = try XCTUnwrap(NotesDatabase(source: fixture.url, log: { logs.append($0) }).available())
        XCTAssertTrue(logs.isEmpty, "The macOS 27 layout must use the database without fallback")
        XCTAssertEqual(Set(snapshot.folders.map(\.id)), Set([10,11,12,13,19].map { "x-coredata://\(uuid)/ICFolder/p\($0)" }))
        XCTAssertEqual(Set(snapshot.notes.map(\.id)), Set([110,111,112,113,119,201].map(id)))
        XCTAssertEqual(snapshot.notes.first { $0.id == id(110) }?.text, "A note\nHello 🌿")
        XCTAssertNil(snapshot.notes.first { $0.id == id(201) }?.text)
        XCTAssertEqual(snapshot.notes.first { $0.id == id(201) }?.snippet, "")
        let descendant = try XCTUnwrap(snapshot.notes.first { $0.id == id(111) })
        let filtered = NoteGuard.filter(tool: "notes_read", args: [:], value: descendant.body(text: "private"),
            blockedFolders: ["Ideas"], isProtectedId: { _ in false }, registerId: { _ in }) as! JSONObject
        XCTAssertEqual(filtered.bool("denied"), true)
    }

    func testMacOS27ConflictingFolderVariantsFailClosed() throws {
        let fixture = try Fixture(macOS27: true)
        try fixture.sql("""
            ALTER TABLE ZICCLOUDSYNCINGOBJECT ADD COLUMN ZFOLDERTYPE1 INTEGER;
            ALTER TABLE ZICCLOUDSYNCINGOBJECT ADD COLUMN ZSMARTFOLDERQUERYJSON1 TEXT;
            UPDATE ZICCLOUDSYNCINGOBJECT SET ZFOLDERTYPE1=2 WHERE Z_PK=10;
            UPDATE ZICCLOUDSYNCINGOBJECT SET ZSMARTFOLDERQUERYJSON1='{}' WHERE Z_PK=12;
            """)
        let snapshot = try NotesDatabase(source: fixture.url).snapshot()
        XCTAssertFalse(snapshot.folders.contains { [10,11,12,19].map { "x-coredata://\(uuid)/ICFolder/p\($0)" }.contains($0.id) })
        XCTAssertTrue(snapshot.folders.contains { $0.id == "x-coredata://\(uuid)/ICFolder/p13" })
    }

    func testMissingSmartFolderColumnRefusesSnapshotWithoutLeakingContent() throws {
        let fixture = try Fixture(macOS27: true)
        try fixture.note(100, folder: 10, text: "SECRET BODY", title: "SECRET TITLE")
        var logs: [String] = []
        let store = NotesDatabase(source: fixture.url, log: { logs.append($0) })
        XCTAssertNotNil(store.available())
        try fixture.sql("ALTER TABLE ZICCLOUDSYNCINGOBJECT DROP COLUMN ZSMARTFOLDERQUERYJSON")
        XCTAssertNil(store.available())
        XCTAssertNil(store.available())
        XCTAssertEqual(logs.count, 1)
        let log = try XCTUnwrap(logs.first)
        XCTAssertTrue(log.contains("ZSMARTFOLDERQUERYJSON"))
        XCTAssertFalse(log.contains("SECRET"))
        XCTAssertFalse(log.contains("Ideas"))
        XCTAssertFalse(log.contains(fixture.directory.path))
    }

    func testDecoderRejectsCorruptTruncatedEncryptedAndEmbeddedBodies() throws {
        XCTAssertEqual(NotesBody.decode(try Self.gzip(Self.protobuf("Text\nCafé 🌿"))), "Text\nCafé 🌿")
        XCTAssertEqual(NotesBody.decode(try Self.gzip(Self.protobuf(""))), "")
        XCTAssertNil(NotesBody.decode(Data([1, 2, 3])))
        let compressed = try Self.gzip(Self.protobuf("Hello"))
        XCTAssertNil(NotesBody.decode(compressed.dropLast()))
        XCTAssertNil(NotesBody.decode(try Self.gzip(Self.protobuf("Table: \u{fffc}"))))
        XCTAssertNil(NotesBody.field(2, in: Data([0x12, 0xff, 0xff, 0xff])))
        XCTAssertNil(NotesBody.field(2, in: Data([0x12] + Array(repeating: 0xff, count: 12))))
        XCTAssertNil(NotesBody.field(2, in: Data([0x12, 0x01, 0x61, 0x00])))
        XCTAssertNil(NotesBody.field(2, in: Data([0x10, 0x01, 0x12, 0x01, 0x61])))
        let fixture = try Fixture()
        try fixture.note(100, folder: 10, locked: true)
        let note = try XCTUnwrap(NotesDatabase(source: fixture.url).snapshot().notes.first)
        XCTAssertNil(note.text)
        XCTAssertEqual(note.snippet, "")
    }

    func testSearchFallsBackOnlyForTheUndecodableCandidate() throws {
        let fixture = try Fixture()
        try fixture.note(100, folder: 10, title: "Readable")
        try fixture.note(101, folder: 11, title: "Corrupt", corrupt: true)
        try fixture.note(102, folder: 12, title: "Other corrupt", corrupt: true)
        let snapshot = try NotesDatabase(source: fixture.url).snapshot()
        var calls: [String] = []
        let read: (String) -> JSONObject = { calls.append($0); return ["body": "Fallback body", "folder": "Drafts", "title": "Corrupt", "modified": "today"] }
        let metadata = try NotesStore.search(snapshot: snapshot, query: "Readable", folder: nil, limit: 25,
                                            searchBody: false, readBody: read)
        XCTAssertEqual(metadata.count, 1)
        XCTAssertEqual(metadata[0].int("characters"), "A note\nHello 🌿".count)
        XCTAssertTrue(calls.isEmpty)
        _ = try NotesStore.search(snapshot: snapshot, query: nil, folder: nil, limit: 1,
                                  searchBody: false, readBody: read)
        XCTAssertTrue(calls.isEmpty, "The limit must stop before decoding the next note")
        let fallback = try NotesStore.search(snapshot: snapshot, query: "body", folder: "Ideas/Drafts", limit: 25,
                                            searchBody: true, readBody: read)
        XCTAssertEqual(fallback.first?.string("id"), id(101))
        XCTAssertEqual(calls, [id(101)])
        XCTAssertEqual(fallback.first?.string("snippet"), "Fallback body")
    }

    func testMappedResultsAndReplaysKeepPrivacyGuard() throws {
        let fixture = try Fixture()
        try fixture.note(100, folder: 10)
        try fixture.note(101, folder: 12, text: "Private text", title: "Private title")
        let snapshot = try NotesDatabase(source: fixture.url).snapshot()
        var protected = Set<String>()
        func filter(_ tool: String, _ value: JSONObject) -> JSONObject {
            NoteGuard.filter(tool: tool, args: [:], value: value, blockedFolders: ["Private"],
                isProtectedId: { protected.contains($0) }, registerId: { protected.insert($0) }) as! JSONObject
        }
        let rows = snapshot.notes.map { $0.metadata(text: $0.text!) }
        let query = filter("notes_query", ["notes": rows])
        XCTAssertEqual(query.int("count"), 1)
        XCTAssertEqual(query.int("suppressed"), 1)
        let privateNote = snapshot.notes[1]
        XCTAssertEqual(filter("notes_read", privateNote.body(text: privateNote.text!)).bool("denied"), true)
        _ = filter("notes_create", ["created": ["id": privateNote.id, "folder": "Private"]])
        XCTAssertTrue(protected.contains(privateNote.id))
        var replay = privateNote.body(text: privateNote.text!)
        replay["folder"] = "Ideas"
        replay["folderPath"] = "Ideas"
        XCTAssertEqual(filter("notes_read", replay).bool("denied"), true, "Moved notes and replays stay protected by id")
        let append = filter("notes_append", ["note": ["id": privateNote.id, "title": privateNote.title]])
        XCTAssertNil(append.object("note")?.string("title"))
        let folders = filter("notes_folders", ["folders": snapshot.folderMetadata])["folders"] as! [JSONObject]
        XCTAssertEqual(folders.first { $0.string("folder") == "Private" }?.bool("readable"), false)
        XCTAssertThrowsError(try NotesStore.appendTarget(snapshot: snapshot, title: privateNote.title,
            folder: "Private", account: nil, blockedFolders: ["Private"], isProtected: { _ in false }))
        XCTAssertThrowsError(try NotesStore.appendTarget(snapshot: snapshot, title: privateNote.title,
            folder: nil, account: nil, blockedFolders: ["Private"], isProtected: { _ in false }))
        XCTAssertThrowsError(try NotesStore.appendTarget(snapshot: snapshot, title: "A note",
            folder: nil, account: nil, blockedFolders: [], isProtected: { _ in true }))
    }

    func testNestedPathPolicyAndWriteClassification() throws {
        let fixture = try Fixture()
        try fixture.note(100, folder: 11)
        let snapshot = try NotesDatabase(source: fixture.url).snapshot()
        let note = snapshot.notes[0]
        let out = NoteGuard.filter(tool: "notes_read", args: [:], value: note.body(text: note.text!),
            blockedFolders: ["Ideas/Drafts"], isProtectedId: { _ in false }, registerId: { _ in }) as! JSONObject
        XCTAssertEqual(out.bool("denied"), true)
        XCTAssertThrowsError(try NotesStore.appendTarget(snapshot: snapshot, title: note.title,
            folder: note.folder.id, account: nil, blockedFolders: ["Drafts"], isProtected: { _ in false }))
        XCTAssertEqual(Auth.requiredScope(forTool: "notes_move"), .write)
        for action in ["create", "rename"] {
            XCTAssertEqual(Auth.requiredScope(forTool: "notes_folder", arguments: ["action": action]), .write)
        }
        let tool = try XCTUnwrap(NotesTools.all.first { $0.name == "notes_folder" })
        XCTAssertThrowsError(try tool.handler(["action": "delete", "name": "Ideas"]))
        XCTAssertThrowsError(try tool.handler(["action": "rename", "folder": "Ideas", "parent": "Drafts", "name": "New"]))
    }

    func testTitleOnlySearchWithCorruptPrivateBodyDoesNotReadBodyOrExposeSnippet() throws {
        let fixture = try Fixture()
        try fixture.note(100, folder: 12, title: "Private title", corrupt: true)
        let snapshot = try NotesDatabase(source: fixture.url).snapshot()
        XCTAssertEqual(snapshot.notes[0].folder.name, "Private")
        let result = try NotesStore.search(snapshot: snapshot, query: nil, folder: nil, limit: 25,
            searchBody: false, readBody: { _ in
                XCTFail("Title-only searches must not read a corrupt private body")
                return [:]
            })
        let filtered = NoteGuard.filter(tool: "notes_query", args: [:], value: ["notes": result],
            blockedFolders: ["Private"], isProtectedId: { _ in false }, registerId: { _ in }) as! JSONObject
        XCTAssertEqual(filtered.int("count"), 0)
        XCTAssertEqual(filtered.int("suppressed"), 1)
    }

    func testBodySearchFallbackMetadataCannotHideMoveIntoBlockedFolder() throws {
        let fixture = try Fixture()
        try fixture.note(100, folder: 10, corrupt: true)
        let snapshot = try NotesDatabase(source: fixture.url).snapshot()
        let result = try NotesStore.search(snapshot: snapshot, query: nil, folder: nil, limit: 25,
            searchBody: true, readBody: { _ in
                ["body": "Fresh private body", "folder": "Private", "title": "Fresh title", "modified": "today"]
            })
        XCTAssertEqual(result[0].string("folder"), "Private")
        XCTAssertNil(result[0].string("folderPath"))
        let filtered = NoteGuard.filter(tool: "notes_query", args: [:], value: ["notes": result],
            blockedFolders: ["Private"], isProtectedId: { _ in false }, registerId: { _ in }) as! JSONObject
        XCTAssertEqual(filtered.int("count"), 0)
        XCTAssertEqual(filtered.int("suppressed"), 1)
    }

    func testPathPoliciesFailClosedWithoutResolvedPaths() throws {
        XCTAssertThrowsError(try NotesStore.requireLeafPolicyForFallback("Ideas/Drafts"))
        XCTAssertNoThrow(try NotesStore.requireLeafPolicyForFallback("Private"))
        let body: JSONObject = ["id": id(100), "folder": "Drafts", "body": "private"]
        let result = NoteGuard.filter(tool: "notes_read", args: [:], value: body,
            blockedFolders: ["Ideas/Drafts"], isProtectedId: { _ in false }, registerId: { _ in }) as! JSONObject
        XCTAssertEqual(result.bool("denied"), true)
        let fixture = try Fixture()
        let snapshot = try NotesDatabase(source: fixture.url).snapshot()
        let parent = try snapshot.resolveFolder("Ideas", account: "Cloud")
        XCTAssertThrowsError(try NotesStore.validateFolderRename(resolved: parent, requested: parent.id,
            blockedFolders: ["Ideas/Drafts"]))
        XCTAssertThrowsError(try NotesStore.validateFolderRename(resolved: nil, requested: "Ideas",
            blockedFolders: ["Private"]))
        XCTAssertNoThrow(try NotesStore.validateFolderRename(resolved: parent, requested: parent.id,
            blockedFolders: ["Private"]))
    }

    func testSnapshotRejectsDatabaseAndSidecarSymlinks() throws {
        let fixture = try Fixture()
        try fixture.note(100, folder: 10)
        let link = fixture.directory.appendingPathComponent("linked.sqlite")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: fixture.url)
        XCTAssertThrowsError(try NotesDatabase(source: link).snapshot())
        let plainCopy = fixture.directory.appendingPathComponent("copy.sqlite")
        try FileManager.default.copyItem(at: fixture.url, to: plainCopy)
        try FileManager.default.createSymbolicLink(at: URL(fileURLWithPath: plainCopy.path + "-wal"),
            withDestinationURL: URL(fileURLWithPath: fixture.url.path + "-wal"))
        XCTAssertThrowsError(try NotesDatabase(source: plainCopy).snapshot())
    }

    func testWritesWaitForDatabaseFlushInsteadOfServingOldSnapshot() throws {
        let fixture = try Fixture()
        try fixture.note(100, folder: 10)
        let store = NotesDatabase(source: fixture.url)
        XCTAssertEqual(try store.snapshot().notes.count, 1)
        store.invalidate(afterWrite: true)
        XCTAssertNil(store.available(), "Use the app while Core Data still has the pre-write generation")
        try fixture.note(101, folder: 11)
        XCTAssertEqual(try store.snapshot().notes.count, 2)
    }

    func testFolderPathsEscapeLiteralSeparators() throws {
        let fixture = try Fixture()
        try fixture.sql("INSERT INTO ZICCLOUDSYNCINGOBJECT (Z_PK,Z_ENT,ZTITLE2,ZOWNER,ZPARENT) VALUES (21,42,'A/B',1,10)")
        let snapshot = try NotesDatabase(source: fixture.url).snapshot()
        let folder = try snapshot.resolveFolder("Ideas/A\\/B", account: "Cloud")
        XCTAssertEqual(folder.name, "A/B")
        XCTAssertEqual(folder.path, "Ideas/A\\/B")
        XCTAssertEqual(try snapshot.resolveFolder(folder.id, account: nil).id, folder.id)
    }

    func testWriteAuditContainsIdentifiersAndActionsOnly() {
        let move = AuditLog.detail(tool: "notes_move", args: ["noteId": id(100), "folder": "Ideas", "title": "Never log"])
        XCTAssertEqual(move["noteId"] as? String, id(100))
        XCTAssertNil(move["title"])
        let folder = AuditLog.detail(tool: "notes_folder", args: ["action": "rename", "name": "Never log"])
        XCTAssertEqual(folder["action"] as? String, "rename")
        XCTAssertNil(folder["name"])
    }

    func testWarmSnapshotTiming() throws {
        let fixture = try Fixture()
        try fixture.sql("BEGIN")
        for pk in 100..<1100 { try fixture.note(pk, folder: 10, text: String(repeating: "Synthetic text\n", count: 50)) }
        try fixture.sql("COMMIT")
        let store = NotesDatabase(source: fixture.url)
        let cold = Date()
        _ = try store.snapshot()
        let coldMS = Date().timeIntervalSince(cold) * 1000
        let start = Date()
        for _ in 0..<100 {
            let snapshot = try store.snapshot()
            XCTAssertEqual(snapshot.folderMetadata.count, 5)
            _ = try snapshot.resolveFolder("Ideas", account: "Cloud")
            _ = try NotesStore.search(snapshot: snapshot, query: "A note", folder: nil, limit: 25,
                searchBody: false, readBody: { _ in XCTFail("Decoded fixture must not call Notes.app"); return [:] })
        }
        print(String(format: "Notes synthetic 1000-note timing: cold %.2f ms; warm snapshot+folders+query+resolve %.3f ms/call", coldMS, Date().timeIntervalSince(start) * 10))
    }
    func testFolderAdapterPreservesTreeCountsAndLinks() throws {
        let fixture = try Fixture()
        try fixture.note(100, folder: 11)
        try fixture.sql("UPDATE ZICCLOUDSYNCINGOBJECT SET ZIDENTIFIER='aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee' WHERE Z_PK=100")
        let snapshot = try NotesDatabase(source: fixture.url).snapshot()
        let folders = NoteFolders.from(snapshot)
        let child = try NoteFolders.resolve("Ideas/Drafts", account: "Cloud", in: folders)
        XCTAssertEqual(child.parentId, "x-coredata://\(uuid)/ICFolder/p10")
        XCTAssertEqual(child.noteCount, 1)
        XCTAssertEqual(child.json.string("path"), "Ideas/Drafts")
        XCTAssertEqual(child.json.string("folderPath"), "Ideas/Drafts")
        XCTAssertEqual(try NoteFolders.resolve(child.id, account: nil, in: folders), child)
        XCTAssertEqual(snapshot.notes[0].identifier, "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee")
    }


    func testBulkMovesUseOnlyTargetedWritesAndPreservePartialResults() throws {
        let fixture = try Fixture()
        try fixture.note(100, folder: 10)
        try fixture.note(101, folder: 10)
        let snapshot = try NotesDatabase(source: fixture.url).snapshot()
        let dest = try NoteFolders.resolve("Ideas/Drafts", account: "Cloud", in: NoteFolders.from(snapshot))
        var scripts: [String] = []
        let result = try NotesOrganize.moveNotes(ids: [id(100), id(101)], to: dest, blocked: [], snapshot: snapshot) { script in
            scripts.append(script)
            return NSAppleEventDescriptor(string: self.id(100) + NotesStore.separator + "moved" + NotesStore.recordSeparator
                + self.id(101) + NotesStore.separator + "error" + NotesStore.recordSeparator)
        }
        XCTAssertEqual(scripts.count, 1)
        XCTAssertTrue(scripts[0].contains("move n to dest"))
        XCTAssertTrue(scripts[0].contains("folderIsOffLimits(container of n, blocked)"))
        XCTAssertTrue(scripts[0].contains("folderIsOffLimits(dest, blocked)"))
        for read in ["name of n", "notes of", "accounts", "body of"] {
            XCTAssertFalse(scripts[0].contains(read), "Move must only read live folder ancestry: \(read)")
        }
        XCTAssertEqual(result.moved.first?.string("id"), id(100))
        XCTAssertEqual(result.moved.first?.string("from"), "Ideas")
        XCTAssertEqual(result.failed.first?.string("id"), id(101))
    }


    func testMovesRejectProtectedSourceAndMissingIDsBeforeWriting() throws {
        let fixture = try Fixture()
        try fixture.note(100, folder: 11)
        let snapshot = try NotesDatabase(source: fixture.url).snapshot()
        let dest = try NoteFolders.resolve("Ideas", account: "Local", in: NoteFolders.from(snapshot))
        let neverWrite: (String) throws -> NSAppleEventDescriptor = { _ in
            XCTFail("Unsafe move must fail before the first write")
            return NSAppleEventDescriptor(string: "")
        }
        XCTAssertThrowsError(try NotesOrganize.moveNotes(ids: [id(100)], to: dest,
            blocked: ["Ideas/Drafts"], snapshot: snapshot, write: neverWrite))
        XCTAssertThrowsError(try NotesOrganize.moveNotes(ids: [id(100), id(999)], to: dest,
            blocked: [], snapshot: snapshot, write: neverWrite))
    }


    func testIncompleteMoveReplyReportsUnknownOutcome() throws {
        let fixture = try Fixture()
        try fixture.note(100, folder: 10)
        let snapshot = try NotesDatabase(source: fixture.url).snapshot()
        let dest = try NoteFolders.resolve("Ideas/Drafts", account: nil, in: NoteFolders.from(snapshot))
        let result = try NotesOrganize.moveNotes(ids: [id(100)], to: dest, blocked: [], snapshot: snapshot) { _ in
            NSAppleEventDescriptor(string: "")
        }
        XCTAssertTrue(result.moved.isEmpty)
        XCTAssertEqual(result.failed.count, 1)
        XCTAssertTrue(result.failed[0].string("reason")?.contains("unknown") == true)
    }


    func testBulkMoveReplayWithholdsProtectedTitles() {
        let value: JSONObject = ["moved": [["id": id(100), "title": "Private title", "from": "Ideas", "to": "Drafts"]]]
        let result = NoteGuard.filter(tool: "notes_move", args: [:], value: value,
            blockedFolders: ["Private"], isProtectedId: { $0 == self.id(100) }, registerId: { _ in }) as! JSONObject
        let moved = result["moved"] as! [JSONObject]
        XCTAssertNil(moved[0].string("title"))
        XCTAssertEqual(moved[0].bool("titleWithheld"), true)
    }


    func testAncestorFolderPoliciesWithholdDescendantBodies() throws {
        let fixture = try Fixture()
        try fixture.note(100, folder: 11)
        let note = try XCTUnwrap(NotesDatabase(source: fixture.url).snapshot().notes.first)
        let result = NoteGuard.filter(tool: "notes_read", args: [:], value: note.body(text: "private"),
            blockedFolders: ["Ideas"], isProtectedId: { _ in false }, registerId: { _ in }) as! JSONObject
        XCTAssertEqual(result.bool("denied"), true)
    }


    func testSchemaVariantsPreservePrivacyAndAccountOwnership() throws {
        for owner in ["ZACCOUNT2", "ZACCOUNT3"] {
            let fixture = try Fixture()
            try fixture.note(100, folder: 11)
            try fixture.note(101, folder: 14)
            try fixture.note(102, folder: 10, deleted: true)
            try fixture.note(103, folder: 10, locked: true)
            try fixture.note(104, folder: 15)
            for (old, new) in [("ZOWNER", owner), ("ZTITLE1", "ZTITLE"), ("ZTITLE2", "ZTITLE3"),
                               ("ZFOLDER", "ZFOLDER2"), ("ZPARENT", "ZPARENT1"),
                               ("ZMARKEDFORDELETION", "ZMARKEDFORDELETION2"),
                               ("ZISHIDDENNOTECONTAINER", owner == "ZACCOUNT2" ? "ZISHIDDENNOTECONTAINER1" : "ZISHIDDENNOTECONTAINER2"),
                               ("ZMODIFICATIONDATE1", "ZMODIFICATIONDATE"),
                               ("ZISPASSWORDPROTECTED", "ZISPASSWORDPROTECTED1")] {
                try fixture.sql("ALTER TABLE ZICCLOUDSYNCINGOBJECT RENAME COLUMN \(old) TO \(new)")
            }
            let snapshot = try NotesDatabase(source: fixture.url).snapshot()
            XCTAssertEqual(Set(snapshot.notes.map(\.id)), [id(100), id(103)])
            XCTAssertEqual(snapshot.notes.first { $0.id == id(100) }?.folder.path, "Ideas/Drafts")
            XCTAssertEqual(snapshot.notes.first { $0.id == id(100) }?.folder.account.name, "Cloud")
            XCTAssertNil(snapshot.notes.first { $0.id == id(103) }?.text)
        }
    }


    func testConflictingPrivacyFlagVariantsFailClosed() throws {
        let fixture = try Fixture()
        for pk in 100...104 { try fixture.note(pk, folder: pk == 103 ? 11 : (pk == 104 ? 12 : 10)) }
        try fixture.sql("""
            ALTER TABLE ZICCLOUDSYNCINGOBJECT ADD COLUMN ZISPASSWORDPROTECTED1 INTEGER;
            ALTER TABLE ZICCLOUDSYNCINGOBJECT ADD COLUMN ZMARKEDFORDELETION1 INTEGER;
            ALTER TABLE ZICCLOUDSYNCINGOBJECT ADD COLUMN ZISHIDDENNOTECONTAINER1 INTEGER;
            ALTER TABLE ZICCLOUDSYNCINGOBJECT ADD COLUMN ZFOLDERTYPE1 INTEGER;
            UPDATE ZICCLOUDSYNCINGOBJECT SET ZISPASSWORDPROTECTED1=1 WHERE Z_PK=100;
            UPDATE ZICCLOUDSYNCINGOBJECT SET ZMARKEDFORDELETION1=1 WHERE Z_PK=101;
            UPDATE ZICCLOUDSYNCINGOBJECT SET ZISHIDDENNOTECONTAINER1=1 WHERE Z_PK=11;
            UPDATE ZICCLOUDSYNCINGOBJECT SET ZFOLDERTYPE1=1 WHERE Z_PK=12;
            """)
        let snapshot = try NotesDatabase(source: fixture.url).snapshot()
        XCTAssertEqual(Set(snapshot.notes.map(\.id)), [id(100), id(102)])
        XCTAssertNil(snapshot.notes.first { $0.id == id(100) }?.text)
        XCTAssertEqual(snapshot.notes.first { $0.id == id(100) }?.snippet, "")
        XCTAssertNotNil(snapshot.notes.first { $0.id == id(102) }?.text)
        XCTAssertFalse(snapshot.folders.contains { ["Drafts", "Private"].contains($0.name) })
    }


    func testInaccessibleAccountIsAnErrorRatherThanAPartialSnapshot() throws {
        let fixture = try Fixture()
        let directory = fixture.directory.appendingPathComponent("Accounts/aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee")
        let fm = FileManager.default
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent("NoteStore.sqlite")
        try Data().write(to: url)
        try fm.setAttributes([.posixPermissions: 0o000], ofItemAtPath: directory.path)
        defer { try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path) }
        var logs: [String] = []
        let store = NotesDatabase(container: fixture.directory, log: { logs.append($0) })
        XCTAssertNil(store.available())
        XCTAssertEqual(logs.count, 1)
        XCTAssertTrue(logs[0].contains("Accounts discovery failed"))
        XCTAssertFalse(logs[0].contains("aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee"))
        XCTAssertFalse(logs[0].contains(fixture.directory.path))
        XCTAssertTrue(logs[0].contains("filesystem code="))
    }


    func testTitleColumnsCanBeSharedAndOwnerVariantsCanCoexist() throws {
        let fixture = try Fixture()
        try fixture.note(100, folder: 11)
        try fixture.sql("""
            UPDATE ZICCLOUDSYNCINGOBJECT SET ZTITLE1=ZTITLE2 WHERE Z_ENT=42;
            ALTER TABLE ZICCLOUDSYNCINGOBJECT DROP COLUMN ZTITLE2;
            ALTER TABLE ZICCLOUDSYNCINGOBJECT ADD COLUMN ZACCOUNT3 INTEGER;
            UPDATE ZICCLOUDSYNCINGOBJECT SET ZACCOUNT3=ZOWNER, ZOWNER=NULL WHERE Z_ENT=42;
            """)
        let snapshot = try NotesDatabase(source: fixture.url).snapshot()
        XCTAssertEqual(snapshot.notes.first?.folder.path, "Ideas/Drafts")
    }


    func testDiscoveryCombinesRootAndAccountStoresAndSupportsAccountOnly() throws {
        let root = try Fixture(), account = try Fixture()
        try root.note(100, folder: 10)
        try account.note(101, folder: 11)
        try account.sql("UPDATE Z_METADATA SET Z_UUID='aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee'; PRAGMA wal_checkpoint(TRUNCATE)")
        let directory = root.directory.appendingPathComponent("Accounts/aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent("NoteStore.sqlite")
        try FileManager.default.copyItem(at: account.url, to: url)
        XCTAssertEqual(try NotesDatabase.sources(in: root.directory).map { $0.resolvingSymlinksInPath() },
                       [root.url, url].map { $0.resolvingSymlinksInPath() })
        let store = NotesDatabase(container: root.directory)
        XCTAssertEqual(try store.snapshot().notes.count, 2)
        try FileManager.default.removeItem(at: root.url)
        XCTAssertEqual(try store.snapshot().notes.count, 1)
        try Data("corrupt".utf8).write(to: url)
        XCTAssertThrowsError(try store.snapshot(), "An unreadable account must not serve a partial cached snapshot")
    }


    func testDiagnosticsListMissingSchemaOnceWithoutNoteContent() throws {
        let fixture = try Fixture()
        try fixture.note(100, folder: 10, text: "SECRET BODY", title: "SECRET TITLE")
        try fixture.sql("ALTER TABLE ZICCLOUDSYNCINGOBJECT RENAME COLUMN ZMARKEDFORDELETION TO UNKNOWN; DROP TABLE ZICNOTEDATA")
        var logs: [String] = []
        let store = NotesDatabase(source: fixture.url, log: { logs.append($0) })
        XCTAssertNil(store.available())
        XCTAssertNil(store.available())
        XCTAssertEqual(logs.count, 1)
        let log = try XCTUnwrap(logs.first)
        for expected in ["exists=true", "readable=true", "schema missing:",
                         "ZMARKEDFORDELETION", "table ZICNOTEDATA", "ZICNOTEDATA.ZDATA"] {
            XCTAssertTrue(log.contains(expected), log)
        }
        XCTAssertFalse(log.contains("SECRET"))
        XCTAssertFalse(log.contains(fixture.directory.path))
    }


    func testDiagnosticsDistinguishMissingPathSQLiteOpenAndPrepare() throws {
        let fixture = try Fixture()
        let missing = fixture.directory.appendingPathComponent("missing.sqlite")
        var logs: [String] = []
        let store = NotesDatabase(source: missing, log: { logs.append($0) })
        XCTAssertNil(store.available())
        XCTAssertFalse(logs[0].contains(missing.path))
        XCTAssertTrue(logs[0].contains("exists=false readable=false"))
        XCTAssertTrue(logs[0].contains("filesystem code="))
        XCTAssertThrowsError(try NotesDatabase.readCopy(missing)) { error in
            XCTAssertTrue(String(describing: error).contains("sqlite3 open code=14"))
        }
        let invalid = fixture.directory.appendingPathComponent("invalid.sqlite")
        try Data("not a database".utf8).write(to: invalid)
        logs.removeAll()
        let corrupt = NotesDatabase(source: invalid, log: { logs.append($0) })
        XCTAssertNil(corrupt.available())
        XCTAssertTrue(logs[0].contains("sqlite3 prepare code=26"), logs[0])
        XCTAssertFalse(logs[0].contains("message="), logs[0])
    }


    func testBodyFallbackReportsReasonOnceWithoutContent() throws {
        let fixture = try Fixture()
        try fixture.note(100, folder: 10, title: "SECRET TITLE", corrupt: true)
        try fixture.note(101, folder: 10, text: "SECRET BODY\u{FFFC}")
        var logs: [String] = []
        let store = NotesDatabase(source: fixture.url, log: { logs.append($0) })
        XCTAssertEqual(store.available()?.notes.count, 2)
        XCTAssertNotNil(store.available())
        XCTAssertEqual(logs.count, 1)
        XCTAssertTrue(logs[0].contains("body-decode fallback"))
        XCTAssertTrue(logs[0].contains("gzip or zlib"))
        XCTAssertTrue(logs[0].contains("embedded object"))
        XCTAssertFalse(logs[0].contains(fixture.url.path))
        XCTAssertFalse(logs[0].contains("SECRET"))
        let attachment = try XCTUnwrap(store.available()?.notes.first { $0.id == id(101) })
        XCTAssertNil(attachment.text, "Reads keep using Notes.app for bodies with embedded objects")
        XCTAssertEqual(attachment.searchText, "SECRET BODY")
    }


    func testStartupSweepsStaleCopiesButPreservesActiveCopiesAndUnrelatedFiles() throws {
        let fixture = try Fixture()
        let fm = FileManager.default
        let stale = fixture.directory.appendingPathComponent("homeport-notes-" + UUID().uuidString)
        try fm.createDirectory(at: stale, withIntermediateDirectories: false)
        try Data("private".utf8).write(to: stale.appendingPathComponent("NoteStore.sqlite"))
        let other = fixture.directory.appendingPathComponent("homeport-notes-unrelated")
        try fm.createDirectory(at: other, withIntermediateDirectories: false)
        let link = fixture.directory.appendingPathComponent("homeport-notes-" + UUID().uuidString)
        try fm.createSymbolicLink(at: link, withDestinationURL: other)
        let fd = open(fixture.directory.appendingPathComponent("homeport-notes.lock").path, O_CREAT | O_RDWR, 0o600)
        XCTAssertGreaterThanOrEqual(fd, 0)
        defer { close(fd) }
        XCTAssertEqual(flock(fd, LOCK_EX), 0)
        NotesDatabase.sweepStaleCopies(directory: fixture.directory, wait: false)
        XCTAssertTrue(fm.fileExists(atPath: stale.path), "Live snapshot lock must prevent deletion")
        XCTAssertEqual(flock(fd, LOCK_UN), 0)
        NotesDatabase.sweepStaleCopies(directory: fixture.directory)
        XCTAssertFalse(fm.fileExists(atPath: stale.path))
        XCTAssertTrue(fm.fileExists(atPath: other.path))
        XCTAssertTrue(fm.fileExists(atPath: link.path))
        XCTAssertTrue(fm.fileExists(atPath: fixture.url.path))
    }


}
