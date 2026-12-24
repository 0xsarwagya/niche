import Foundation
import os

/// A user-defined weather adapter: a URL template with `{lat}`/`{lon}`, API-key placement, and a
/// response field mapping (dot-paths). Conforms to WeatherProvider so the glance code is unchanged.
/// Config is untrusted: requests are validated (https only, non-local host) and the key — read from
/// the Keychain, never the JSON — is sent only to the adapter's own origin, redirects included.
struct DeclarativeWeatherProvider: WeatherProvider, Codable, Sendable {
    let id: String
    let name: String
    let url: String
    let keyParam: String?
    let keyHeader: String?
    let map: FieldMap

    struct FieldMap: Codable, Sendable {
        let temperature: String
        let condition: String
        let observedAt: String?
    }

    private static let maxResponseBytes = 256 * 1024
    private static let timeout: TimeInterval = 8

    var needsKey: Bool { keyParam != nil || keyHeader != nil }

    /// Valid when it builds a secure request; used to drop malformed adapters on load (fail closed).
    var isValid: Bool {
        (try? makeRequest(latitude: 0, longitude: 0, apiKey: nil)) != nil
    }

    func current(latitude: Double, longitude: Double) async throws -> WeatherSnapshot {
        let request = try makeRequest(latitude: latitude, longitude: longitude, apiKey: Keychain.key(for: id))
        let (data, response) = try await URLSession.shared.data(for: request, delegate: SameOriginRedirects())
        guard let http = response as? HTTPURLResponse else { throw WeatherError.invalidResponse }
        guard http.statusCode == 200 else { throw WeatherError.http(status: http.statusCode) }
        guard data.count <= Self.maxResponseBytes else { throw WeatherError.responseTooLarge }
        let json = try JSONSerialization.jsonObject(with: data)
        guard let temperature = Self.double(at: map.temperature, in: json) else { throw WeatherError.mappingFailed }
        let condition = Self.int(at: map.condition, in: json) ?? 0
        return WeatherSnapshot(temperatureCelsius: temperature, conditionCode: condition, observedAt: .now)
    }

    func makeRequest(latitude: Double, longitude: Double, apiKey: String?) throws -> URLRequest {
        let filled = url
            .replacingOccurrences(of: "{lat}", with: String(latitude))
            .replacingOccurrences(of: "{lon}", with: String(longitude))
        guard var components = URLComponents(string: filled) else { throw WeatherError.invalidURL }
        guard components.scheme?.lowercased() == "https" else { throw WeatherError.insecureURL }
        guard let host = components.url?.host(percentEncoded: false)?.lowercased(), Self.isPublicHost(host) else {
            throw WeatherError.insecureURL
        }
        if let keyParam, let apiKey {
            var items = components.queryItems ?? []
            items.append(URLQueryItem(name: keyParam, value: apiKey))
            components.queryItems = items
        }
        guard let finalURL = components.url else { throw WeatherError.invalidURL }
        var request = URLRequest(url: finalURL, timeoutInterval: Self.timeout)
        if let keyHeader, let apiKey {
            request.setValue(apiKey, forHTTPHeaderField: keyHeader)
        }
        return request
    }

    /// Names are not resolved, so a public name that points at a local address still passes.
    static func isPublicHost(_ host: String) -> Bool {
        guard host.wholeMatch(of: /[a-z0-9._:\-]+/) != nil else { return false }
        if host.contains(":") { return PublicAddress.isPublic(ipv6: host) }
        // The system resolver also reads short, octal, hex and integer forms, so only a canonical address passes.
        if host.contains(/(^|\.)([0-9]+|0x[0-9a-f]*)$/) { return PublicAddress.isPublic(ipv4: host) }
        let localSuffixes = [".localhost", ".local", "."]
        return host != "localhost" && !localSuffixes.contains(where: host.hasSuffix)
    }

    static func value(at path: String, in json: Any) -> Any? {
        var current: Any? = json
        for part in path.split(separator: ".") {
            if let index = Int(part), let array = current as? [Any], index >= 0, index < array.count {
                current = array[index]
            } else if let dictionary = current as? [String: Any] {
                current = dictionary[String(part)]
            } else {
                return nil
            }
        }
        return current
    }

    static func double(at path: String, in json: Any) -> Double? {
        switch value(at: path, in: json) {
        case let number as NSNumber: number.doubleValue
        case let string as String: Double(string)
        default: nil
        }
    }

    static func int(at path: String, in json: Any) -> Int? {
        switch value(at: path, in: json) {
        case let number as NSNumber: number.intValue
        case let string as String: Int(string)
        default: nil
        }
    }
}

/// Refuses any redirect that leaves the original https origin, so the API key cannot follow it.
private final class SameOriginRedirects: NSObject, URLSessionTaskDelegate {
    private static let logger = Logger(subsystem: "com.niche.app", category: "SameOriginRedirects")

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest
    ) async -> URLRequest? {
        if let origin = Self.httpsOrigin(of: task.originalRequest?.url), Self.httpsOrigin(of: request.url) == origin {
            return request
        }
        Self.logger.warning("weather adapter redirect refused, status: \(response.statusCode)")
        return nil
    }

    private static func httpsOrigin(of url: URL?) -> String? {
        guard let url, url.scheme?.lowercased() == "https", let host = url.host()?.lowercased() else { return nil }
        return "\(host):\(url.port ?? 443)"
    }
}

/// Tells public IP addresses from loopback, unspecified, link-local and private ones.
private enum PublicAddress {
    private static let localIPv4Ranges: [(network: UInt32, prefixLength: UInt32)] = [
        (0x0000_0000, 8), // 0.0.0.0/8
        (0x0A00_0000, 8), // 10.0.0.0/8
        (0x6440_0000, 10), // 100.64.0.0/10
        (0x7F00_0000, 8), // 127.0.0.0/8
        (0xA9FE_0000, 16), // 169.254.0.0/16
        (0xAC10_0000, 12), // 172.16.0.0/12
        (0xC0A8_0000, 16), // 192.168.0.0/16
    ]

    private static let localIPv6Ranges: [(network: UInt64, prefixLength: UInt64)] = [
        (0xFC00_0000_0000_0000, 7), // fc00::/7
        (0xFE80_0000_0000_0000, 10), // fe80::/10
        (0xFEC0_0000_0000_0000, 10), // fec0::/10
        (0x0064_FF9B_0001_0000, 48), // 64:ff9b:1::/48
    ]

    static func isPublic(ipv4 host: String) -> Bool {
        let octets = host.split(separator: ".", omittingEmptySubsequences: false).compactMap { UInt8($0) }
        guard octets.count == 4, octets.map(String.init).joined(separator: ".") == host else { return false }
        return !isLocal(ipv4: octets.reduce(0) { $0 << 8 | UInt32($1) })
    }

    static func isPublic(ipv6 host: String) -> Bool {
        var address = in6_addr()
        guard inet_pton(AF_INET6, host, &address) == 1 else { return false }
        return withUnsafeBytes(of: address) { bytes in
            let high = UInt64(bigEndian: bytes.loadUnaligned(as: UInt64.self))
            let low = UInt64(bigEndian: bytes.loadUnaligned(fromByteOffset: 8, as: UInt64.self))
            return !isLocal(ipv6High: high, low: low)
        }
    }

    private static func isLocal(ipv4 address: UInt32) -> Bool {
        localIPv4Ranges.contains { (address ^ $0.network) >> (32 - $0.prefixLength) == 0 }
    }

    private static func isLocal(ipv6High high: UInt64, low: UInt64) -> Bool {
        if let ipv4 = embeddedIPv4(high: high, low: low) { return isLocal(ipv4: ipv4) }
        return localIPv6Ranges.contains { (high ^ $0.network) >> (64 - $0.prefixLength) == 0 }
    }

    /// The IPv4 address inside a compatible (which covers `::` and `::1`), mapped, NAT64 or 6to4 address.
    private static func embeddedIPv4(high: UInt64, low: UInt64) -> UInt32? {
        switch (high, low >> 32) {
        case (0, 0), (0, 0xFFFF), (0x0064_FF9B_0000_0000, 0): UInt32(truncatingIfNeeded: low)
        case _ where high >> 48 == 0x2002: UInt32(truncatingIfNeeded: high >> 16)
        default: nil
        }
    }
}
