//
//  MPDB.swift
//  Mixpanel
//
//  Created by Jared McFarland on 7/2/21.
//  Copyright © 2021 Mixpanel. All rights reserved.
//

import Foundation
import SQLite3

class MPDB {
    private var connection: OpaquePointer?
    private let SQLITE_TRANSIENT = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
    private let DB_FILE_NAME: String = "MPDB.sqlite"

    let apiToken: String

    init(token: String) {
        // token can be instanceName which can be any string so we strip all non-alhpanumeric characters to prevent SQL errors
        apiToken = String(token.unicodeScalars.filter({ CharacterSet.alphanumerics.contains($0) }))
        open()
    }

    deinit {
        close()
    }

    private func pathToDb() -> String? {
        let manager = FileManager.default
        #if os(iOS)
        let url = manager.urls(for: .libraryDirectory, in: .userDomainMask).last
        #else
        let url = manager.urls(for: .cachesDirectory, in: .userDomainMask).last
        #endif  // os(iOS)

        guard let urlUnwrapped = url?.appendingPathComponent(apiToken + "_" + DB_FILE_NAME).path else {
            return nil
        }
        return urlUnwrapped
    }

    private func tableNameFor(_ persistenceType: PersistenceType) -> String {
        return "mixpanel_\(apiToken)_\(persistenceType)"
    }

    private func reconnect() {
        MixpanelLogger.warn(message: "No database connection found. Calling MPDB.open()")
        open()
    }

    func open() {
        if apiToken.isEmpty {
            MixpanelLogger.error(message: "Project token must not be empty. Database cannot be opened.")
            return
        }
        if let dbPath = pathToDb() {
            // On iOS (excluding Mac Catalyst and simulator), use SQLITE_OPEN_FILEPROTECTION_COMPLETEUNTILFIRSTUSERAUTHENTICATION
            // so the database and its WAL/SHM files remain accessible in the background after first
            // unlock. Without this, WAL file fsync/pwrite can hang indefinitely when the screen is
            // locked during background execution, causing a watchdog kill.
            // Mac Catalyst and the simulator use macOS/host file systems with no Data Protection,
            // so the flag is unnecessary and can cause issues there.
            #if os(iOS) && !targetEnvironment(macCatalyst) && !targetEnvironment(simulator)
            let openFlags =
                SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE
                | SQLITE_OPEN_FILEPROTECTION_COMPLETEUNTILFIRSTUSERAUTHENTICATION
            // The open flag only covers files SQLite creates, so files left by older SDK versions
            // are updated too.
            for path in databaseFilePaths(dbPath) where FileManager.default.fileExists(atPath: path) {
                do {
                    try FileManager.default.setAttributes(
                        [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
                        ofItemAtPath: path)
                } catch {
                    MixpanelLogger.warn(
                        message: "Unable to set file protection at path: \(path), error: \(error)")
                }
            }
            #else
            let openFlags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE
            #endif
            if sqlite3_open_v2(dbPath, &connection, openFlags, nil)
                != SQLITE_OK
            {
                logSqlError(message: "Error opening or creating database at path: \(dbPath)")
                close()
            } else {
                MixpanelLogger.info(
                    message: "Successfully opened connection to database at path: \(dbPath)")
                if let db = connection {
                    let pragmaString = "PRAGMA journal_mode=WAL;"
                    var pragmaStatement: OpaquePointer?
                    if sqlite3_prepare_v2(db, pragmaString, -1, &pragmaStatement, nil) == SQLITE_OK {
                        if sqlite3_step(pragmaStatement) == SQLITE_ROW {
                            // The pragma returns the journal mode actually in effect.
                            let mode = sqlite3_column_text(pragmaStatement, 0).map { String(cString: $0) }
                            if mode == "wal" {
                                MixpanelLogger.info(message: "SQLite journal mode set to wal")
                            } else {
                                MixpanelLogger.warn(
                                    message: "Could not enable journal_mode=WAL, using \(mode ?? "unknown")")
                            }
                        } else {
                            logSqlError(message: "Failed to enable journal_mode=WAL")
                        }
                    } else {
                        logSqlError(message: "PRAGMA journal_mode=WAL statement could not be prepared")
                    }
                    sqlite3_finalize(pragmaStatement)
                } else {
                    reconnect()
                }
                createTablesAndIndexes()
            }
        }
    }

    func close() {
        sqlite3_close(connection)
        connection = nil
        MixpanelLogger.info(message: "Connection to database closed.")
    }

    /// The database file plus its WAL and shared-memory files.
    private func databaseFilePaths(_ dbPath: String) -> [String] {
        return [dbPath, dbPath + "-wal", dbPath + "-shm"]
    }

    private func recreate() {
        close()
        if let dbPath = pathToDb() {
            // Remove the WAL too, otherwise its frames can be replayed into the new database.
            let manager = FileManager.default
            for path in databaseFilePaths(dbPath) where manager.fileExists(atPath: path) {
                do {
                    try manager.removeItem(atPath: path)
                    MixpanelLogger.info(message: "Deleted database file at path: \(path)")
                } catch let error {
                    MixpanelLogger.error(
                        message: "Unable to remove database file at path: \(path), error: \(error)")
                }
            }
        }
        reconnect()
    }

    private func createTableFor(_ persistenceType: PersistenceType) {
        if let db = connection {
            let tableName = tableNameFor(persistenceType)
            let createTableString =
                "CREATE TABLE IF NOT EXISTS \(tableName)(id integer primary key autoincrement,data blob,time real,flag integer);"
            var createTableStatement: OpaquePointer?
            if sqlite3_prepare_v2(db, createTableString, -1, &createTableStatement, nil) == SQLITE_OK {
                if sqlite3_step(createTableStatement) == SQLITE_DONE {
                    MixpanelLogger.info(message: "\(tableName) table created")
                } else {
                    logSqlError(message: "\(tableName) table create failed")
                }
            } else {
                logSqlError(message: "CREATE statement for table \(tableName) could not be prepared")
            }
            sqlite3_finalize(createTableStatement)
        } else {
            reconnect()
        }
    }

    private func createIndexFor(_ persistenceType: PersistenceType) {
        if let db = connection {
            let tableName = tableNameFor(persistenceType)
            let indexName = "idx_\(persistenceType)_time"
            let createIndexString = "CREATE INDEX IF NOT EXISTS \(indexName) ON \(tableName) (time);"
            var createIndexStatement: OpaquePointer?
            if sqlite3_prepare_v2(db, createIndexString, -1, &createIndexStatement, nil) == SQLITE_OK {
                if sqlite3_step(createIndexStatement) == SQLITE_DONE {
                    MixpanelLogger.info(message: "\(indexName) index created")
                } else {
                    logSqlError(message: "\(indexName) index creation failed")
                }
            } else {
                logSqlError(message: "CREATE statement for index \(indexName) could not be prepared")
            }
            sqlite3_finalize(createIndexStatement)
        } else {
            reconnect()
        }
    }

    private func createTablesAndIndexes() {
        createTableFor(PersistenceType.events)
        createIndexFor(PersistenceType.events)
        createTableFor(PersistenceType.people)
        createIndexFor(PersistenceType.people)
        createTableFor(PersistenceType.groups)
        createIndexFor(PersistenceType.groups)
    }

    func insertRow(_ persistenceType: PersistenceType, data: Data, flag: Bool = false) {
        if let db = connection {
            let tableName = tableNameFor(persistenceType)
            let insertString = "INSERT INTO \(tableName) (data, flag, time) VALUES(?, ?, ?);"
            var insertStatement: OpaquePointer?
            data.withUnsafeBytes { rawBuffer in
                if let pointer = rawBuffer.baseAddress {
                    if sqlite3_prepare_v2(db, insertString, -1, &insertStatement, nil) == SQLITE_OK {
                        sqlite3_bind_blob(insertStatement, 1, pointer, Int32(rawBuffer.count), SQLITE_TRANSIENT)
                        sqlite3_bind_int(insertStatement, 2, flag ? 1 : 0)
                        sqlite3_bind_double(insertStatement, 3, Date().timeIntervalSince1970)
                        if sqlite3_step(insertStatement) == SQLITE_DONE {
                            MixpanelLogger.info(message: "Successfully inserted row into table \(tableName)")
                        } else {
                            logSqlError(message: "Failed to insert row into table \(tableName)")
                            recreate()
                        }
                    } else {
                        logSqlError(message: "INSERT statement for table \(tableName) could not be prepared")
                        recreate()
                    }
                    sqlite3_finalize(insertStatement)
                }
            }
        } else {
            reconnect()
        }
    }

    func deleteRows(_ persistenceType: PersistenceType, ids: [Int32] = [], isDeleteAll: Bool = false) {
        if let db = connection {
            let tableName = tableNameFor(persistenceType)
            let deleteString =
                "DELETE FROM \(tableName)\(isDeleteAll ? "" : " WHERE id IN \(idsSqlString(ids))")"
            var deleteStatement: OpaquePointer?
            if sqlite3_prepare_v2(db, deleteString, -1, &deleteStatement, nil) == SQLITE_OK {
                if sqlite3_step(deleteStatement) == SQLITE_DONE {
                    MixpanelLogger.info(message: "Successfully deleted rows from table \(tableName)")
                } else {
                    logSqlError(message: "Failed to delete rows from table \(tableName)")
                    recreate()
                }
            } else {
                logSqlError(message: "DELETE statement for table \(tableName) could not be prepared")
                recreate()
            }
            sqlite3_finalize(deleteStatement)
        } else {
            reconnect()
        }
    }

    private func idsSqlString(_ ids: [Int32] = []) -> String {
        var sqlString = "("
        for id in ids {
            sqlString += "\(id),"
        }
        sqlString = String(sqlString.dropLast())
        sqlString += ")"
        return sqlString
    }

    /// Returns true only when SQLite applied the update. On a SQLite error the database is
    /// recreated, as in every other write path.
    @discardableResult
    func updateRow(_ persistenceType: PersistenceType, id: Int32, data: Data, flag: Bool) -> Bool {
        if let db = connection {
            let tableName = tableNameFor(persistenceType)
            let updateString = "UPDATE \(tableName) SET data = ?, flag = ? WHERE id = ?;"
            var updateStatement: OpaquePointer?
            var succeeded = false
            var failed = false
            data.withUnsafeBytes { rawBuffer in
                if let pointer = rawBuffer.baseAddress {
                    if sqlite3_prepare_v2(db, updateString, -1, &updateStatement, nil) == SQLITE_OK {
                        sqlite3_bind_blob(updateStatement, 1, pointer, Int32(rawBuffer.count), SQLITE_TRANSIENT)
                        sqlite3_bind_int(updateStatement, 2, flag ? 1 : 0)
                        sqlite3_bind_int(updateStatement, 3, id)
                        if sqlite3_step(updateStatement) == SQLITE_DONE {
                            MixpanelLogger.info(message: "Successfully updated row \(id) in table \(tableName)")
                            succeeded = true
                        } else {
                            logSqlError(message: "Failed to update row \(id) in table \(tableName)")
                            failed = true
                        }
                    } else {
                        logSqlError(message: "UPDATE statement for table \(tableName) could not be prepared")
                        failed = true
                    }
                    sqlite3_finalize(updateStatement)
                }
            }
            // Recreate only after finalizing: SQLite won't close a connection with a live statement,
            // and a clean close is what removes the WAL file.
            if failed {
                recreate()
            }
            return succeeded
        } else {
            reconnect()
            return false
        }
    }

    func deleteRows(_ persistenceType: PersistenceType, flag: Bool) {
        if let db = connection {
            let tableName = tableNameFor(persistenceType)
            let deleteString = "DELETE FROM \(tableName) WHERE flag = \(flag ? 1 : 0)"
            var deleteStatement: OpaquePointer?
            var failed = false
            if sqlite3_prepare_v2(db, deleteString, -1, &deleteStatement, nil) == SQLITE_OK {
                if sqlite3_step(deleteStatement) == SQLITE_DONE {
                    MixpanelLogger.info(message: "Successfully deleted flag=\(flag) rows from table \(tableName)")
                } else {
                    logSqlError(message: "Failed to delete flag=\(flag) rows from table \(tableName)")
                    failed = true
                }
            } else {
                logSqlError(message: "DELETE statement for table \(tableName) could not be prepared")
                failed = true
            }
            sqlite3_finalize(deleteStatement)
            // Recreate only after finalizing: SQLite won't close a connection with a live statement.
            if failed {
                recreate()
            }
        } else {
            reconnect()
        }
    }

    /// Returns true only when a transaction was opened. Callers must stop on false: their writes
    /// would otherwise autocommit one by one and the later commit would report failure.
    @discardableResult
    func beginTransaction() -> Bool {
        return execute("BEGIN TRANSACTION;")
    }

    /// Returns true only when an open transaction was committed. On a failed commit the database
    /// is recreated.
    @discardableResult
    func commitTransaction() -> Bool {
        guard let db = connection else {
            return false
        }
        // No open transaction means an earlier write in this transaction already recreated the
        // database. Committing now would fail and delete the fresh database a second time, and the
        // transaction's work is already lost, so report failure.
        if sqlite3_get_autocommit(db) != 0 {
            return false
        }
        if sqlite3_exec(db, "COMMIT TRANSACTION;", nil, nil, nil) != SQLITE_OK {
            logSqlError(message: "Failed to commit transaction")
            // Closing the connection rolls back the open transaction, so later writes can't run
            // inside it.
            recreate()
            return false
        }
        return true
    }

    private func execute(_ sql: String) -> Bool {
        if let db = connection {
            if sqlite3_exec(db, sql, nil, nil, nil) != SQLITE_OK {
                logSqlError(message: "Failed to execute: \(sql)")
                return false
            }
            return true
        } else {
            reconnect()
            return false
        }
    }

    /// Reads up to `numRows` decodable rows, after skipping the first `offset` rows. Rows whose
    /// data can't be decoded are deleted and the read is repeated, so they can't fill a batch and
    /// hide the readable rows behind them.
    func readRows(_ persistenceType: PersistenceType, numRows: Int, flag: Bool = false, offset: Int = 0)
        -> [InternalProperties]
    {
        var deletedIds = Set<Int32>()
        while true {
            let (rows, unreadableIds) = selectRows(
                persistenceType, numRows: numRows, flag: flag, offset: offset)
            // Stop once every row decoded, or if rows already deleted come back, meaning the delete
            // didn't take effect and re-reading would loop forever.
            if unreadableIds.isEmpty || !deletedIds.isDisjoint(with: unreadableIds) {
                return rows
            }
            MixpanelLogger.warn(
                message:
                    "Deleting \(unreadableIds.count) unreadable rows from table \(tableNameFor(persistenceType))")
            deleteRows(persistenceType, ids: unreadableIds)
            deletedIds.formUnion(unreadableIds)
        }
    }

    /// One read of up to `numRows` rows. Returns the decoded rows and the ids of rows that have no
    /// data or whose data isn't a JSON object.
    private func selectRows(_ persistenceType: PersistenceType, numRows: Int, flag: Bool, offset: Int)
        -> (rows: [InternalProperties], unreadableIds: [Int32])
    {
        var rows: [InternalProperties] = []
        var unreadableIds: [Int32] = []
        if let db = connection {
            let tableName = tableNameFor(persistenceType)
            var selectString = """
                SELECT id, data FROM \(tableName) WHERE flag = \(flag ? 1 : 0) \
                ORDER BY time\(numRows == Int.max ? "" : " LIMIT \(numRows)")
                """
            // SQLite only accepts OFFSET after a LIMIT
            if offset > 0 {
                selectString += numRows == Int.max ? " LIMIT -1 OFFSET \(offset)" : " OFFSET \(offset)"
            }
            var selectStatement: OpaquePointer?
            var rowsRead: Int = 0
            if sqlite3_prepare_v2(db, selectString, -1, &selectStatement, nil) == SQLITE_OK {
                while sqlite3_step(selectStatement) == SQLITE_ROW {
                    autoreleasepool {
                        let id = sqlite3_column_int(selectStatement, 0)
                        if let blob = sqlite3_column_blob(selectStatement, 1) {
                            let blobLength = sqlite3_column_bytes(selectStatement, 1)
                            let data = Data(bytes: blob, count: Int(blobLength))

                            if let jsonObject = JSONHandler.deserializeData(data) as? InternalProperties {
                                var entity = jsonObject
                                entity["id"] = id
                                rows.append(entity)
                            } else {
                                unreadableIds.append(id)
                            }
                            rowsRead += 1
                        } else {
                            logSqlError(message: "No blob found in data column for row in \(tableName)")
                            unreadableIds.append(id)
                        }
                    }
                }
                if rowsRead > 0 {
                    MixpanelLogger.info(message: "Successfully read \(rowsRead) from table \(tableName)")
                }
            } else {
                logSqlError(message: "SELECT statement for table \(tableName) could not be prepared")
            }
            sqlite3_finalize(selectStatement)
        } else {
            reconnect()
        }
        return (rows, unreadableIds)
    }

    private func logSqlError(message: String? = nil) {
        if let db = connection {
            if let msg = message {
                MixpanelLogger.error(message: msg)
            }
            let sqlError = String(cString: sqlite3_errmsg(db)!)
            MixpanelLogger.error(message: sqlError)
        } else {
            reconnect()
        }
    }
}
