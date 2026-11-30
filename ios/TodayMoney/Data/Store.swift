import Foundation
import SwiftData
import TodayMoneyCore

/// 端末に保存するデータ。Web 版と同じ JSON（バックアップと同じ形）を1件まるごと保存する。
/// iOS が知らない項目も JSON のまま残るので、Web 版との行き来で情報を失わない。
@Model
final class StoredDocument {
    @Attribute(.unique) var key: String
    var json: Data
    var updatedAt: Date
    init(key: String = "main", json: Data, updatedAt: Date = .now) {
        self.key = key; self.json = json; self.updatedAt = updatedAt
    }
}

/// 変更の直前の状態（復元ポイント）。新しいものから一定数だけ残す。
@Model
final class StoredSnapshot {
    var createdAt: Date
    var reason: String
    var json: Data
    init(createdAt: Date = .now, reason: String, json: Data) {
        self.createdAt = createdAt; self.reason = reason; self.json = json
    }
}

enum MoneySchema {
    static let models: [any PersistentModel.Type] = [StoredDocument.self, StoredSnapshot.self]

    static func container(inMemory: Bool) throws -> ModelContainer {
        let schema = Schema(models)
        let config = ModelConfiguration("MyMoney", schema: schema, isStoredInMemoryOnly: inMemory)
        return try ModelContainer(for: schema, configurations: [config])
    }
}

/// SwiftData の保存先（監査 B01：本体と復元ポイントを1回の save で書き、失敗したら取り消す）
final class SwiftDataPersistence: MoneyPersistence {
    let context: ModelContext
    static let snapshotLimit = 20
    #if DEBUG
    /// 試験用：起動引数 -failSaves で保存を必ず失敗させる（監査 T01）
    static var failSaves = ProcessInfo.processInfo.arguments.contains("-failSaves")
    #endif
    init(context: ModelContext) { self.context = context }

    func loadDocument() throws -> Data? {
        try context.fetch(FetchDescriptor<StoredDocument>(predicate: #Predicate { $0.key == "main" })).first?.json
    }

    func save(document: Data, snapshot: (reason: String, data: Data)?) throws {
        do {
            #if DEBUG
            if Self.failSaves { throw NSError(domain: "MyMoney", code: 28, userInfo: [NSLocalizedDescriptionKey: "試験用に保存を失敗させています（-failSaves）"]) }
            #endif
            if let s = snapshot {
                context.insert(StoredSnapshot(reason: s.reason, json: s.data))
                let all = try context.fetch(FetchDescriptor<StoredSnapshot>(sortBy: [SortDescriptor(\.createdAt, order: .reverse)]))
                for old in all.dropFirst(Self.snapshotLimit) { context.delete(old) }
            }
            if let stored = try context.fetch(FetchDescriptor<StoredDocument>(predicate: #Predicate { $0.key == "main" })).first {
                stored.json = document; stored.updatedAt = .now
            } else {
                context.insert(StoredDocument(json: document))
            }
            try context.save()
        } catch {
            context.rollback()
            throw error
        }
    }
}
