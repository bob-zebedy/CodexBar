import CoreFoundation
import Foundation

nonisolated struct AppServerRPCError: Error {
    let code: Int?
    let message: String
    let data: Data?
}

/// 响应结构无效时要重连, 如果只是 result 无法解码, 则只让当前请求失败
nonisolated enum AppServerRPC {
    static func isBoolean(_ value: Any?) -> Bool {
        // JSONSerialization 会把布尔值和整数都解成 NSNumber, 不能让 true 匹配请求 ID 1
        guard let number = value as? NSNumber else { return false }
        return CFGetTypeID(number) == CFBooleanGetTypeID()
    }

    static func integer(_ value: Any?) -> Int? {
        isBoolean(value) ? nil : value as? Int
    }

    static func encode(method: String, id: Int?, params: [String: Any]?) throws -> Data {
        var object: [String: Any] = ["method": method]
        if let id {
            object["id"] = id
        }
        if let params {
            object["params"] = params
        }
        return try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes])
    }

    static func decode<Response: Decodable>(_ object: [String: Any], as _: Response.Type) throws -> Response {
        guard (object["error"] != nil) != (object["result"] != nil) else {
            throw AppServerError.invalidServerResponse
        }
        if let error = object["error"] {
            guard let error = error as? [String: Any], let message = error["message"] as? String else {
                throw AppServerError.invalidServerResponse
            }
            let code = integer(error["code"])
            guard error["code"] == nil || code != nil else { throw AppServerError.invalidServerResponse }
            let detail = try error["data"].map {
                try JSONSerialization.data(withJSONObject: $0, options: [.fragmentsAllowed, .sortedKeys, .withoutEscapingSlashes])
            }
            throw AppServerError.serverError(AppServerRPCError(code: code, message: message, data: detail))
        }
        do {
            let payload = try JSONSerialization.data(withJSONObject: object["result"]!, options: [.fragmentsAllowed])
            return try JSONDecoder().decode(Response.self, from: payload)
        } catch {
            throw AppServerError.invalidResponsePayload
        }
    }

    static func permitsRetry(_ method: String) -> Bool {
        ["account/read", "account/rateLimits/read", "config/read", "model/list", "configRequirements/read"].contains(method)
    }
}
