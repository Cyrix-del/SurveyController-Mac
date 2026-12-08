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
}
