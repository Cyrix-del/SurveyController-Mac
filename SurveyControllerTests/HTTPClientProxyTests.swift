import Foundation
import Network
import XCTest
@testable import SurveyController

final class HTTPClientProxyTests: XCTestCase {
    func test_authenticated_proxy_uses_http_connect_configuration() throws {
        let client = HTTPClient()
        let session = client.sessionForProxy("192.0.2.10:8080:test-user:test:password")
        defer { session.invalidateAndCancel() }

        let configuration = session.configuration
        XCTAssertNil(configuration.connectionProxyDictionary)
        XCTAssertEqual(configuration.proxyConfigurations.count, 1)
        let proxy = try XCTUnwrap(configuration.proxyConfigurations.first)
        XCTAssertFalse(proxy.allowFailover)
    }

    func test_plain_proxy_keeps_host_and_port_in_legacy_configuration() throws {
        let client = HTTPClient()
        let session = client.sessionForProxy("192.0.2.10:8080")
        defer { session.invalidateAndCancel() }

        let configuration = session.configuration
        let proxy = try XCTUnwrap(configuration.connectionProxyDictionary)
        XCTAssertEqual(proxy[kCFNetworkProxiesHTTPProxy] as? String, "192.0.2.10")
        XCTAssertEqual(proxy[kCFNetworkProxiesHTTPPort] as? Int, 8080)
        XCTAssertEqual(proxy[kCFNetworkProxiesHTTPSProxy] as? String, "192.0.2.10")
        XCTAssertEqual(proxy[kCFNetworkProxiesHTTPSPort] as? Int, 8080)
        XCTAssertTrue(configuration.proxyConfigurations.isEmpty)
    }

    func test_proxy_authentication_error_is_a_proxy_connection_failure() {
        let error = NSError(domain: NSPOSIXErrorDomain, code: Int(EAUTH))
        guard case .proxyConnection = HTTPClient.classifyTransportFailure(error, usingProxy: true) else {
            return XCTFail("Rejected proxy credentials must not be treated as an uncertain submission")
        }
    }

    func test_nested_proxy_authentication_error_is_a_proxy_connection_failure() {
        let underlying = NSError(domain: NSPOSIXErrorDomain, code: Int(EAUTH))
        let error = NSError(
            domain: NSURLErrorDomain, code: URLError.unknown.rawValue,
            userInfo: [NSUnderlyingErrorKey: underlying]
        )
        guard case .proxyConnection = HTTPClient.classifyTransportFailure(error, usingProxy: true) else {
            return XCTFail("Wrapped proxy authentication errors must retain their classification")
        }
    }

    func test_authentication_error_without_proxy_remains_a_network_failure() {
        let error = NSError(domain: NSPOSIXErrorDomain, code: Int(EAUTH))
        guard case .network = HTTPClient.classifyTransportFailure(error, usingProxy: false) else {
            return XCTFail("Direct requests must not be classified as proxy failures")
        }
    }

    func test_authenticated_proxy_configuration_sends_credentials_only_to_proxy() async throws {
        let proxy = try HTTPConnectProxyFixture(rejectCredentials: false)
        let port = try await proxy.start()
        let client = HTTPClient()
        let address = "127.0.0.1:\(port):test-user:test:password"
        defer { client.sessionForProxy(address).invalidateAndCancel() }
        do {
            let configurations = client.sessionForProxy(address).configuration.proxyConfigurations
            let response = try await proxy.request(using: configurations)
            XCTAssertTrue(response.hasPrefix("HTTP/1.1 200 OK\r\n"))
            XCTAssertTrue(response.hasSuffix("\r\n\r\nOK"))
            let (connectRequests, originRequests) = await proxy.requests()
            XCTAssertTrue(connectRequests.allSatisfy { $0.hasPrefix("CONNECT fixture.invalid:80 HTTP/1.1\r\n") })
            XCTAssertTrue(connectRequests.contains { $0.contains(HTTPConnectProxyFixture.authorizationHeader) })
            XCTAssertEqual(originRequests.count, 1)
            XCTAssertTrue(originRequests.first?.hasPrefix("GET /fixture HTTP/1.1\r\n") == true)
            XCTAssertFalse(originRequests.contains { $0.lowercased().contains("proxy-authorization:") })
            await proxy.stop()
        } catch {
            await proxy.stop()
            throw error
        }
    }

    func test_rejected_connect_credentials_fail_before_sending_submission() async throws {
        let proxy = try HTTPConnectProxyFixture(rejectCredentials: true)
        let port = try await proxy.start()
        let client = HTTPClient()
        let address = "127.0.0.1:\(port):test-user:test:password"
        defer { client.sessionForProxy(address).invalidateAndCancel() }
        var request = URLRequest(url: URL(string: "https://fixture.invalid/fixture")!)
        request.httpMethod = "POST"
        request.httpBody = Data("fixture=offline".utf8)
        request.timeoutInterval = 3
        do {
            _ = try await client.send(request, proxyAddress: address, followRedirects: false)
            XCTFail("Rejected proxy credentials must fail the request")
        } catch {
            switch error {
            case TransportError.proxyConnection:
                break
            default:
                XCTFail("Expected a proxy connection failure, got \(error)")
            }
        }
        let (connectRequests, originRequests) = await proxy.requests()
        XCTAssertTrue(connectRequests.contains { $0.contains(HTTPConnectProxyFixture.authorizationHeader) })
        XCTAssertTrue(originRequests.isEmpty)
        await proxy.stop()
    }
}

private actor HTTPConnectProxyFixture {
    static let authorizationHeader = "Proxy-Authorization: Basic " + Data("test-user:test:password".utf8).base64EncodedString()

    private let listener: NWListener
    private let queue = DispatchQueue(label: "surveycontroller.tests.connect-proxy")
    private let rejectCredentials: Bool
    private var connections: [NWConnection] = []
    private var connectRequests: [String] = []
    private var originRequests: [String] = []

    init(rejectCredentials: Bool) throws {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        listener = try NWListener(using: parameters)
        self.rejectCredentials = rejectCredentials
    }

    func start() async throws -> UInt16 {
        listener.newConnectionHandler = { connection in
            Task { await self.handle(connection) }
        }
        return try await withCheckedThrowingContinuation { continuation in
            let listener = listener
            listener.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    listener.stateUpdateHandler = nil
                    continuation.resume(returning: listener.port!.rawValue)
                case .failed(let error):
                    listener.stateUpdateHandler = nil
                    continuation.resume(throwing: error)
                default:
                    break
                }
            }
            listener.start(queue: queue)
        }
    }

    func request(using configurations: [ProxyConfiguration]) async throws -> String {
        // Exercise the session's proxy configuration without relaxing the app's HTTPS-only policy.
        let privacy = NWParameters.PrivacyContext(description: "proxy-test")
        privacy.proxyConfigurations = configurations
        let parameters = NWParameters.tcp
        parameters.setPrivacyContext(privacy)
        let connection = NWConnection(host: "fixture.invalid", port: 80, using: parameters)
        connection.start(queue: queue)
        queue.asyncAfter(deadline: .now() + 3) { connection.cancel() }
        defer { connection.cancel() }
        try await send("GET /fixture HTTP/1.1\r\nHost: fixture.invalid\r\nConnection: close\r\n\r\n", to: connection)
        var response = Data()
        while let data = try await receive(connection) { response.append(data) }
        return String(decoding: response, as: UTF8.self)
    }

    func requests() -> ([String], [String]) {
        (connectRequests, originRequests)
    }

    func stop() {
        listener.newConnectionHandler = nil
        listener.cancel()
        for connection in connections { connection.cancel() }
        connections.removeAll()
    }

    private func handle(_ connection: NWConnection) async {
        connections.append(connection)
        connection.start(queue: queue)
        defer { connection.cancel() }
        do {
            let request = try await receiveHeaders(connection)
            connectRequests.append(request)
            guard !rejectCredentials, request.contains(Self.authorizationHeader) else {
                try await send(
                    "HTTP/1.1 407 Proxy Authentication Required\r\nProxy-Authenticate: Basic realm=\"fixture\"\r\nContent-Length: 0\r\nConnection: close\r\n\r\n",
                    to: connection
                )
                return
            }
            try await send("HTTP/1.1 200 Connection Established\r\n\r\n", to: connection)
            originRequests.append(try await receiveHeaders(connection))
            try await send("HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\nOK", to: connection)
        } catch {
            connection.cancel()
        }
    }

    private func receiveHeaders(_ connection: NWConnection) async throws -> String {
        var buffer = Data()
        while buffer.range(of: Data("\r\n\r\n".utf8)) == nil {
            guard let data = try await receive(connection) else { throw URLError(.badServerResponse) }
            buffer.append(data)
        }
        return String(decoding: buffer, as: UTF8.self)
    }

    private func receive(_ connection: NWConnection) async throws -> Data? {
        try await withCheckedThrowingContinuation { continuation in
            connection.receive(minimumIncompleteLength: 1, maximumLength: 16_384) { data, _, _, error in
                if let error {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume(returning: data)
                }
            }
        }
    }

    private func send(_ text: String, to connection: NWConnection) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            connection.send(content: Data(text.utf8), completion: .contentProcessed { error in
                if let error {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume()
                }
            })
        }
    }
}
