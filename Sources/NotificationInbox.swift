import notify
import Combine
import Darwin
import Foundation
import SQLite3

struct IslandNotification: Equatable {
    let appName: String
    let bundleID: String?
    let title: String
    let body: String
}

enum NotificationStoreIssue: Error {
    case permission, unavailable
}

final class NotificationInbox: ObservableObject {
    @Published private(set) var issue: NotificationStoreIssue?
    var onNotification: ((IslandNotification) -> Void)?

    private let database: URL
    private let queue = DispatchQueue(label: "org.musicisland.notification-store", qos: .userInitiated)
    private var session: NotificationStoreSession?
    private let banners = LiveNotificationBanners()
    // Match each delivery across the two sources once; identical messages from
    // the same source are still separate notifications.
    private var unmatched: [(item: IslandNotification, banner: Bool, time: TimeInterval)] = []

    private func deliver(_ item: IslandNotification, banner: Bool) {
        let now = ProcessInfo.processInfo.systemUptime
        unmatched.removeAll { now - $0.time > 12 }
        if let match = unmatched.firstIndex(where: {
            $0.banner != banner && $0.item.bundleID?.lowercased() == item.bundleID?.lowercased()
                && $0.item.title == item.title && $0.item.body == item.body
        }) {
            unmatched.remove(at: match)
            return
        }
        unmatched.append((item, banner, now))
        onNotification?(item)
    }

    func refreshBannerAccess() {
        if session != nil { banners.connect() }
    }

    init(database: URL = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Group Containers/group.com.apple.usernoted/db2/db")) {
        self.database = database
    }

    func start() {
        stop()
        let reader = NotificationStoreSession(database: database)
        session = reader
        reader.report = { [weak self, weak reader] notifications, error in
            DispatchQueue.main.async {
                guard let self, let reader, self.session === reader else { return }
                if self.issue != error { self.issue = error }
                for notification in notifications { self.deliver(notification, banner: false) }
            }
        }
        banners.start { [weak self] item in self?.deliver(item, banner: true) }
        queue.async { reader.start(on: self.queue) }
    }

    func stop() {
        if let session { queue.async { session.stop() } }
        banners.stop()
        unmatched.removeAll()
        session = nil
        if issue != nil { issue = nil }
    }
}

// All file callbacks and SQLite reads run on the same serial queue.
private final class NotificationStoreSession {
    let database: URL
    var report: (([IslandNotification], NotificationStoreIssue?) -> Void)?
    private struct Watch {
        let inode: ino_t
        let device: dev_t
        let source: DispatchSourceFileSystemObject
    }

    private var watches: [String: Watch] = [:]
    private var queue: DispatchQueue?
    private var connection: OpaquePointer?
    private var previous: [Data: Double]?
    private let startedAt = Date.timeIntervalSinceReferenceDate

    private var deliveryToken: Int32?
    private var commitCheck: DispatchWorkItem?

    init(database: URL) {
        self.database = database
    }

    func start(on queue: DispatchQueue) {
        self.queue = queue
        var token: Int32 = 0
        let status = notify_register_dispatch("com.apple.ec.NotificationCenter.notificationDelivered", &token, queue) { [weak self] _ in
            self?.readAfterWrite()
        }
        if status == NOTIFY_STATUS_OK { deliveryToken = token }
        reconcileWatches()
        refresh()
    }

    private func reconcileWatches() {
        guard let queue else { return }
        let directory = database.deletingLastPathComponent()
        // The directory signals creation/replacement. SQLite can append a commit
        // to an existing WAL without changing the directory at all.
        var paths = [directory.path, database.path, database.path + "-wal"]
        let parent = directory.deletingLastPathComponent().path
        if !FileManager.default.fileExists(atPath: directory.path) {
            paths.append(parent)
        } else {
            watches.removeValue(forKey: parent)?.source.cancel()
        }
        for path in paths {
            var info = stat()
            let exists = stat(path, &info) == 0
            if exists, let watch = watches[path], watch.inode == info.st_ino,
               watch.device == info.st_dev { continue }
            if path == database.path, let connection {
                sqlite3_close(connection)
                self.connection = nil
            }
            watches.removeValue(forKey: path)?.source.cancel()
            guard exists else { continue }
            let fd = open(path, O_EVTONLY | O_CLOEXEC)
            guard fd >= 0 else { continue }
            guard fstat(fd, &info) == 0 else { close(fd); continue }
            let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd,
                eventMask: [.write, .extend, .rename, .delete, .revoke], queue: queue)
            source.setCancelHandler { close(fd) }
            source.setEventHandler { [weak self] in
                guard let self, self.queue != nil else { return }
                self.reconcileWatches()
                self.readAfterWrite()
            }
            watches[path] = Watch(inode: info.st_ino, device: info.st_dev, source: source)
            source.resume()
        }
    }

    // A WAL write can wake the reader just before the writer publishes its commit.
    // Read immediately, then recheck once after the burst, without an idle timer.
    private func readAfterWrite() {
        guard let queue else { return }
        refresh()
        commitCheck?.cancel()
        let check = DispatchWorkItem { [weak self] in self?.refresh() }
        commitCheck = check
        queue.asyncAfter(deadline: .now() + .milliseconds(45), execute: check)
    }

    func stop() {
        if let deliveryToken { notify_cancel(deliveryToken) }
        deliveryToken = nil
        commitCheck?.cancel()
        commitCheck = nil
        queue = nil
        for watch in watches.values { watch.source.cancel() }
        watches.removeAll()
        if let connection { sqlite3_close(connection) }
        connection = nil
    }

    private func refresh() {
        if connection == nil {
            var handle: OpaquePointer?
            guard sqlite3_open_v2(database.path, &handle, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else {
                let cause = sqlite3_system_errno(handle)
                sqlite3_close(handle)
                report?([], cause == EACCES || cause == EPERM ? .permission : .unavailable)
                return
            }
            connection = handle
            sqlite3_busy_timeout(handle, 500)
        }
        let db = connection
        let sql = """
            SELECT r.uuid, r.delivered_date, a.identifier, r.data
            FROM record AS r JOIN app AS a ON a.app_id = r.app_id
            WHERE r.delivered_date >= ? AND r.uuid IS NOT NULL
            -- 以前显示全部来源；注释掉下一行即可恢复。
              AND a.identifier COLLATE NOCASE IN ('com.tencent.xinWeChat', 'com.openai.chat', 'com.openai.codex')
            ORDER BY r.delivered_date, r.rec_id
            """
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
            report?([], .unavailable)
            return
        }

        sqlite3_bind_double(statement, 1, startedAt)
        var snapshot: [Data: Double] = [:]
        var notifications: [IslandNotification] = []
        var step = sqlite3_step(statement)
        while step == SQLITE_ROW {
            defer { step = sqlite3_step(statement) }
            guard let bytes = sqlite3_column_blob(statement, 0) else { continue }
            let uuid = Data(bytes: bytes, count: Int(sqlite3_column_bytes(statement, 0)))
            let delivered = sqlite3_column_double(statement, 1)
            snapshot[uuid] = delivered
            // On enable, include only arrivals since this session started. Thereafter,
            // match actual delivery identities across checkpoints and row-number reuse.
            guard delivered >= startedAt, previous?[uuid] != delivered,
                  let identifier = sqlite3_column_text(statement, 2),
                  let payload = sqlite3_column_blob(statement, 3) else { continue }
            let data = Data(bytes: payload, count: Int(sqlite3_column_bytes(statement, 3)))
            if let notification = Self.decode(data, identifier: String(cString: identifier)) {
                notifications.append(notification)
            }
        }
        guard step == SQLITE_DONE else {
            report?([], .unavailable)
            return
        }
        previous = snapshot
        report?(notifications, nil)
    }

    private static func decode(_ data: Data, identifier: String) -> IslandNotification? {
        guard let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let request = plist["req"] as? [String: Any] else { return nil }
        let title = request["titl"] as? String ?? ""
        let body = ["subt", "body"].compactMap { request[$0] as? String }.filter { !$0.isEmpty }.joined(separator: " · ")
        guard !title.isEmpty || !body.isEmpty else { return nil }
        return IslandNotification(appName: identifier, bundleID: identifier, title: String(title.prefix(160)),
                                  body: String(body.prefix(500)))
    }
}
