import Foundation
import Testing
@testable import Niche

struct DeclarativeWeatherProviderTests {
    private func sample(
        url: String = "https://api.example.com/w?lat={lat}&lon={lon}",
        keyParam: String? = "appid",
        keyHeader: String? = nil
    ) -> DeclarativeWeatherProvider {
        DeclarativeWeatherProvider(
            id: "x", name: "X", url: url, keyParam: keyParam, keyHeader: keyHeader,
            map: .init(temperature: "main.temp", condition: "weather.0.id", observedAt: nil)
        )
    }

    @Test func mapsNestedTemperature() throws {
        let json = try JSONSerialization.jsonObject(with: Data(#"{"main":{"temp":12.5}}"#.utf8))
        #expect(DeclarativeWeatherProvider.double(at: "main.temp", in: json) == 12.5)
    }

    @Test func mapsArrayCondition() throws {
        let json = try JSONSerialization.jsonObject(with: Data(#"{"weather":[{"id":802}]}"#.utf8))
        #expect(DeclarativeWeatherProvider.int(at: "weather.0.id", in: json) == 802)
    }

    @Test func keyGoesInQueryParam() throws {
        let request = try sample().makeRequest(latitude: 1, longitude: 2, apiKey: "secret")
        let items = URLComponents(url: try #require(request.url), resolvingAgainstBaseURL: false)?.queryItems ?? []
        #expect(items.contains(URLQueryItem(name: "appid", value: "secret")))
    }

    @Test func keyGoesInHeader() throws {
        let request = try sample(keyParam: nil, keyHeader: "X-Api-Key")
            .makeRequest(latitude: 1, longitude: 2, apiKey: "secret")
        #expect(request.value(forHTTPHeaderField: "X-Api-Key") == "secret")
    }

    @Test func httpURLRejected() {
        #expect(throws: WeatherError.self) {
            try sample(url: "http://api.example.com/w?lat={lat}&lon={lon}", keyParam: nil)
                .makeRequest(latitude: 1, longitude: 2, apiKey: nil)
        }
    }

    @Test func localhostRejected() {
        #expect(throws: WeatherError.self) {
            try sample(url: "https://localhost/w?lat={lat}&lon={lon}", keyParam: nil)
                .makeRequest(latitude: 1, longitude: 2, apiKey: nil)
        }
    }

    @Test(arguments: [
        "", "localhost.", "LOCALHOST", "api.localhost", "printer.local", "printer.local.", "api.example.com.",
        "localhost%2e", "127.0.0.1", "127.0.0.2", "127.0.0.1.", "127.1", "0x7f.1", "2130706433", "0177.0.0.1",
        "0127.0.0.1", "010.0.0.1", "0192.168.1.1", "[127.0.0.1]", "[10.0.0.1]", "[localhost]", "[printer.local]",
        "example.com@127.0.0.1", "127.0.0.1%20x", "127.0.0.1%00.example.com", "1.1.1", "lo\u{AD}calhost",
        "%EF%BD%8Cocalhost", "local%C2%ADhost",
        "127%2e0%2e0%2e1", "１２７.0.0.1", "0.0.0.0", "0", "10.0.0.1", "100.64.0.1", "100.127.255.255", "169.254.169.254",
        "172.16.0.1", "172.31.255.255", "192.168.1.1",
        "[::]", "[::1]", "[0:0:0:0:0:0:0:1]", "[::1%25lo0]", "[fe80::1]", "[fe80::1%25en0]", "[febf::1]",
        "[fec0::1]", "[fc00::1]", "[fd12::1]", "[::ffff:127.0.0.1]", "[::ffff:c0a8:101]", "[::127.0.0.1]",
        "[64:ff9b::10.0.0.1]", "[64:ff9b:1::1]", "[2002:7f00:1::]",
    ])
    func localHostRejected(host: String) {
        #expect(throws: WeatherError.insecureURL) {
            try sample(url: "https://\(host)/w?lat={lat}&lon={lon}").makeRequest(latitude: 1, longitude: 2, apiKey: nil)
        }
    }

    @Test(arguments: [
        "api.example.com", "localhost.example.com", "mylocalhost", "10.example.com", "fd12.example.com",
        "münchen.de", "API.example.com", "my_api.example.com", "127.0.0.1@example.com", "api.example.com:8443",
        "1.1.1.1", "9.255.255.255", "11.0.0.0", "100.63.255.255", "100.128.0.0", "126.255.255.255", "128.0.0.0",
        "169.253.255.255", "172.15.255.255", "172.32.0.0", "192.167.255.255", "192.169.0.0",
        "[2606:4700:4700::1111]", "[::ffff:1.1.1.1]", "[64:ff9b::1.1.1.1]", "[2002:101:101::]",
    ])
    func publicHostAccepted(host: String) {
        #expect(throws: Never.self) {
            try sample(url: "https://\(host)/w?lat={lat}&lon={lon}").makeRequest(latitude: 1, longitude: 2, apiKey: nil)
        }
    }

    @Test(arguments: [
        "https://elsewhere.test/w", "https://api.redirect.test/w", "https://redirect.test:8443/w",
        "http://redirect.test/w", "https://127.0.0.1/w",
        "https://redirect.test./w", "https://redirect.test/start?target=https://elsewhere.test/w",
    ])
    func redirectRefused(target: String) async {
        await #expect(throws: WeatherError.http(status: 302)) {
            try await fetchRedirected(to: target)
        }
    }

    @Test(arguments: ["https://redirect.test/w", "https://REDIRECT.test:443/w"])
    func sameOriginRedirectFollowed(target: String) async throws {
        #expect(try await fetchRedirected(to: target).temperatureCelsius == 12.5)
    }

    private func fetchRedirected(to target: String) async throws -> WeatherSnapshot {
        URLProtocol.registerClass(RedirectStub.self)
        var components = try #require(URLComponents(string: "https://redirect.test/start"))
        components.queryItems = [URLQueryItem(name: "target", value: target)]
        let url = try #require(components.url)
        return try await sample(url: url.absoluteString, keyParam: nil).current(latitude: 1, longitude: 2)
    }
}

/// Answers `/start` with a redirect to its `target` query item, and `/w` with a weather reading.
private final class RedirectStub: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool {
        ["/start", "/w"].contains(request.url?.path)
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url else { return }
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        if let target = items.first(where: { $0.name == "target" })?.value.flatMap(URL.init(string:)) {
            redirect(from: url, to: target)
        } else {
            respond(from: url, status: 200, body: #"{"main":{"temp":12.5}}"#)
        }
    }

    override func stopLoading() {}

    private func redirect(from url: URL, to target: URL) {
        if let response = HTTPURLResponse(url: url, statusCode: 302, httpVersion: nil, headerFields: nil) {
            client?.urlProtocol(self, wasRedirectedTo: URLRequest(url: target), redirectResponse: response)
        }
        respond(from: url, status: 302, body: "")
    }

    private func respond(from url: URL, status: Int, body: String) {
        guard let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil) else { return }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
}
