import Foundation

/// Internal failures used by the proxy core. Nothing is ever written to a log.
enum ProxyError: Error, LocalizedError {
    case eof
    case badRequest
    case badGateway
    case timeout

    var errorDescription: String? {
        switch self {
        case .eof: return "连接已关闭"
        case .badRequest: return "请求格式错误"
        case .badGateway: return "无法连接目标主机"
        case .timeout: return "连接超时"
        }
    }
}
