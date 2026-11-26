import CryptoKit
import Foundation
import Observation
import Security
import TodayMoneyCore

@MainActor
@Observable
final class ChatGPTBridge {
    private static let origin = URL(string: "https://today-money-mcp.at5tram98.workers.dev")!
    private static let keychain: [String: Any] = [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: "TodayMoney.ChatGPT",
        kSecAttrAccount as String: "relay-device",
    ]

    private(set) var enabled = false
    private(set) var connected = false
    private(set) var configured = false
    @ObservationIgnored private var generation = UUID()
    @ObservationIgnored private let session = URLSession(configuration: .ephemeral, delegate: NoRedirect(), delegateQueue: nil)

    init() {
        configured = readToken() != nil
    }

    nonisolated static func revision(_ doc: MoneyDocument) -> String {
        var root = doc.root
        root.removeValue(forKey: "backupMeta")
        let bytes = SHA256.hash(data: JSONValue.object(root).data)
        return bytes.map { String(format: "%02x", $0) }.joined()
    }

    static var mcpURL: URL { origin.appendingPathComponent("mcp") }

    func configure(_ token: String) throws {
        let value = token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard value.range(of: #"^[A-Za-z0-9_-]{43}$"#, options: .regularExpression) != nil else {
            throw MoneyMCP.Invalid("中継サーバーの43文字の端末キーを入力してください。")
        }
        let attributes: [String: Any] = [kSecValueData as String: Data(value.utf8)]
        var status = SecItemUpdate(Self.keychain as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound {
            var item = Self.keychain.merging(attributes) { _, value in value }
            item[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
            status = SecItemAdd(item as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw MoneyMCP.Invalid("端末キーを保存できませんでした。") }
        configured = true
    }

    func setEnabled(_ value: Bool) {
        enabled = value && configured
        if !enabled { connected = false }
    }

    func pair() async throws -> String {
        let result = try await post("pair")
        guard let code = result["code"]?.stringValue else { throw MoneyMCP.Invalid("接続コードを取得できませんでした。") }
        return code
    }

    func revoke() async throws {
        setEnabled(false)
        _ = try await post("revoke")
        let status = SecItemDelete(Self.keychain as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw MoneyMCP.Invalid("接続は解除されました。端末キーを消去できませんでした。")
        }
        configured = false
    }

    private func readToken() -> String? {
        var query = Self.keychain
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var value: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &value) == errSecSuccess,
              let data = value as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    private func request(_ path: String) throws -> URLRequest {
        guard let credential = readToken() else { throw MoneyMCP.Invalid("端末キーを登録してください。") }
        var request = URLRequest(url: Self.origin.appendingPathComponent("device").appendingPathComponent(path))
        request.setValue("Bearer " + credential, forHTTPHeaderField: "Authorization")
        return request
    }

    private func post(_ path: String) async throws -> JSONValue {
        var request = try request(path)
        request.httpMethod = "POST"
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
            throw MoneyMCP.Invalid("中継サーバーに接続できません。端末キーとデプロイ状況を確認してください。")
        }
        return try JSONValue.parse(data)
    }

    func keepConnected(model: AppModel, isAvailable: @MainActor () -> Bool) async {
        let ticket = UUID()
        generation = ticket
        defer { if generation == ticket { connected = false } }
        var delay = 1
        while !Task.isCancelled && enabled && isAvailable() {
            do {
                var request = try request("connect")
                guard let url = request.url, var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return }
                components.scheme = "wss"
                request.url = components.url
                let socket = session.webSocketTask(with: request)
                socket.maximumMessageSize = 65_536
                try await withTaskCancellationHandler {
                    socket.resume()
                    defer { socket.cancel(with: .goingAway, reason: nil) }
                    while !Task.isCancelled && enabled && isAvailable() {
                        let message = try await socket.receive()
                        guard !Task.isCancelled, enabled, isAvailable(), generation == ticket else { return }
                        guard case .string(let text) = message, let frame = try? JSONValue.parse(text) else { continue }
                        if frame["ready"]?.boolValue == true {
                            connected = true
                            delay = 1
                            continue
                        }
                        guard connected, let id = frame["id"]?.stringValue, let tool = frame["tool"]?.stringValue,
                              let deadline = frame["deadline"]?.doubleValue else { continue }
                        let args = frame["args"] ?? .object([:])
                        guard Date().timeIntervalSince1970 * 1000 < deadline else { continue }
                        var response: [String: JSONValue] = ["id": .string(id)]
                        do {
                            let data: JSONValue
                            if ["mymoney_acf_update", "mymoney_action"].contains(tool) {
                                data = try model.applyChatGPT(tool, arguments: args)
                            } else {
                                let document = model.doc
                                data = try await Task.detached(priority: .userInitiated) {
                                    let result = try MoneyMCP.read(tool, args: args, doc: document)
                                    return result.merging(.object(["revision": .string(Self.revision(document))]))
                                }.value
                            }
                            response["data"] = data
                        } catch let problem as MoneyMCP.Invalid {
                            response["error"] = .string(problem.localizedDescription)
                        } catch {
                            response["error"] = .string("端末で処理できませんでした。MyMoneyの記録と入力を確認してください。")
                        }
                        guard !Task.isCancelled, enabled, isAvailable(), generation == ticket else { return }
                        let output = JSONValue.object(response).canonical
                        if output.utf8.count <= 250_000 {
                            try await socket.send(.string(output))
                        } else {
                            try await socket.send(.string(JSONValue.object(["id": .string(id),
                                "error": .string("結果の件数を減らして取得してください。")]).canonical))
                        }
                    }
                } onCancel: {
                    socket.cancel(with: .goingAway, reason: nil)
                }
            } catch {
                if generation == ticket { connected = false }
            }
            try? await Task.sleep(for: .seconds(delay))
            delay = min(delay * 2, 15)
        }
    }
}

private final class NoRedirect: NSObject, URLSessionTaskDelegate, Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}
