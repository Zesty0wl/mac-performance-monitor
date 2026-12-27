import Foundation
import MacPerfMonitorCore
import Network
import XCTest

@testable import MacPerfMonitorRemote

final class AddressRuleTests: XCTestCase {
    func testRangesCoverTheirAddressesOnly() throws {
        let rule = try AddressRule("192.168.1.77/24")
        XCTAssertEqual(rule.description, "192.168.1.0/24")
        XCTAssertTrue(rule.contains(try XCTUnwrap(NetworkAddress("192.168.1.255"))))
        XCTAssertFalse(rule.contains(try XCTUnwrap(NetworkAddress("192.168.2.1"))))
        let odd = try AddressRule("10.0.0.0/9")
        XCTAssertTrue(odd.contains(try XCTUnwrap(NetworkAddress("10.127.255.255"))))
        XCTAssertFalse(odd.contains(try XCTUnwrap(NetworkAddress("10.128.0.0"))))
    }

    func testIPv4InsideIPv6MatchesTheIPv4Rule() throws {
        let address = try XCTUnwrap(NetworkAddress("::ffff:192.168.1.5"))
        XCTAssertTrue(AddressRule.permits(address, in: [try AddressRule("192.168.1.0/24")]))
        XCTAssertFalse(AddressRule.permits(address, in: [try AddressRule("fe80::/10")]))
    }

    func testPublicAndOverlappingRangesAreRefused() {
        for text in [
            "0.0.0.0/0", "8.8.8.8", "10.0.0.0/7", "::/0", "2001:db8::1", "100.64.0.1",
            "192.168.0.0/15", "172.32.0.1", "::ffff:8.8.8.8",
        ] {
            XCTAssertThrowsError(try AddressRule(text), text) {
                XCTAssertEqual($0 as? AddressRule.ParseError, .notLocal(text))
            }
        }
        for text in [
            "", "192.168.1", "192.168.1.0/33", "192.168.1.0/-1", "192.168.1.0/", "a/b/c",
            "office.local", "192.168.1.0/+4",
        ] {
            XCTAssertThrowsError(try AddressRule(text), text) {
                XCTAssertEqual($0 as? AddressRule.ParseError, .malformed(text))
            }
        }
    }

    func testNothingIsPermittedByAnEmptyList() throws {
        XCTAssertFalse(
            AddressRule.permits(try XCTUnwrap(NetworkAddress("192.168.1.5")), in: []))
        XCTAssertFalse(AddressRule.permits(try XCTUnwrap(NetworkAddress("127.0.0.1")), in: []))
    }

    func testStoredRulesAreCheckedAgain() {
        XCTAssertThrowsError(
            try JSONDecoder().decode([AddressRule].self, from: Data(#"["0.0.0.0/0"]"#.utf8)))
    }

    func testVirtualInterfacesAreLeftOut() {
        XCTAssertTrue(LocalNetwork.isPhysical("en0"))
        XCTAssertTrue(LocalNetwork.isPhysical("bridge0"))
        for name in ["bridge100", "utun3", "awdl0", "llw0", "lo0", "vmenet0"] {
            XCTAssertFalse(LocalNetwork.isPhysical(name), name)
        }
    }
}

final class PairingCodeTests: XCTestCase {
    private func code() throws -> PairingCode {
        PairingCode(
            fingerprint: try RemoteIdentity.generate().fingerprint, port: 47_391,
            addresses: [
                try XCTUnwrap(NetworkAddress("192.168.1.5")),
                try XCTUnwrap(NetworkAddress("fe80::1")),
            ], hostName: "studio.local")
    }

    func testRoundTripSurvivesWrappingWhenPasted() throws {
        let code = try code()
        let wrapped = " " + code.text.prefix(30) + "\n  " + code.text.dropFirst(30) + "\n"
        XCTAssertEqual(try PairingCode(String(wrapped)), code)
    }

    func testDamageIsNoticed() throws {
        let text = try code().text
        for offset in [6, 20, 60, 90] {
            var characters = Array(text)
            characters[offset] = characters[offset] == "A" ? "B" : "A"
            XCTAssertThrowsError(try PairingCode(String(characters)))
        }
        XCTAssertThrowsError(try PairingCode(String(text.dropLast(3))))
        XCTAssertThrowsError(try PairingCode("hello")) {
            XCTAssertEqual($0 as? PairingCode.ParseError, .notACode)
        }
        XCTAssertThrowsError(try PairingCode("MPM2-abcdef")) {
            XCTAssertEqual($0 as? PairingCode.ParseError, .newerVersion)
        }
    }

    func testEveryCodeIsDifferent() throws {
        XCTAssertNotEqual(try code().secret, try code().secret)
    }

    func testSessionEndsByTimeAndNotByWrongAnswers() throws {
        let code = try code()
        let viewer = try RemoteIdentity.generate().fingerprint
        let good = PairingCode.proof(
            secret: code.secret, host: code.fingerprint, viewer: viewer)
        let start = Date()
        let session = PairingSession(code: code, now: start)
        XCTAssertFalse(
            session.accepts(proof: good, viewer: viewer, at: start.addingTimeInterval(601)))
        // Proof made for one viewer is no use to another.
        let other = try RemoteIdentity.generate().fingerprint
        XCTAssertFalse(session.accepts(proof: good, viewer: other, at: start))
        XCTAssertFalse(session.accepts(proof: Data(), viewer: viewer, at: start))
        XCTAssertTrue(session.accepts(proof: good, viewer: viewer, at: start))
        for _ in 0..<1000 {
            XCTAssertFalse(session.accepts(proof: Data(count: 32), viewer: viewer, at: start))
        }
        XCTAssertTrue(session.accepts(proof: good, viewer: viewer, at: start))
    }
}

final class RemoteMessageTests: XCTestCase {
    func testDatesSurviveExactly() throws {
        // A process is recognised by its start time, so it must not be rounded.
        let identity = ProcessIdentity(
            pid: 41, startTime: Date(timeIntervalSince1970: 1_798_000_000.123457))
        let call = RemoteCall.window(
            from: identity.startTime, to: identity.startTime, identities: [identity])
        let frame = try RemoteFrame.encode(RemoteRequest(id: 7, call: call), compress: false)
        let back = try RemoteFrame.decode(
            RemoteRequest.self, body: frame.dropFirst(8), expanded: 0)
        XCTAssertEqual(back.call, call)
    }

    func testCompressedReplyRoundTripsAndLyingSizesFail() throws {
        let fields = (0..<500).map { #"{"name":"field\#($0)","value":"1"}"# }
        let json = #"{"date":1,"source":"raw","fields":[\#(fields.joined(separator: ","))]}"#
        let record = try JSONDecoder().decode(ExplorerMachineRecord.self, from: Data(json.utf8))
        let frame = try RemoteFrame.encode(
            RemoteResponse(id: 1, reply: .machineRow(record)), compress: true)
        let size = try XCTUnwrap(RemoteFrame.lengths(frame.prefix(8)))
        XCTAssertGreaterThan(size.expanded, size.length)
        let body = Data(frame.dropFirst(8))
        let back = try RemoteFrame.decode(
            RemoteResponse.self, body: body, expanded: size.expanded)
        guard case .machineRow(let decoded?) = back.reply else { return XCTFail("wrong reply") }
        XCTAssertEqual(decoded.fields, record.fields)
        for wrong in [size.expanded - 1, 10, RemoteFrame.maximumExpandedReply + 1] {
            XCTAssertThrowsError(
                try RemoteFrame.decode(RemoteResponse.self, body: body, expanded: wrong))
        }
    }

    func testUnreasonableArgumentsAreInvalid() {
        let now = Date()
        let old = now.addingTimeInterval(-200 * 86_400)
        let identity = ProcessIdentity(pid: 1, startTime: now)
        XCTAssertTrue(RemoteCall.window(from: now, to: now, identities: []).isValid)
        for call: RemoteCall in [
            .window(from: old, to: now, identities: []),
            .window(from: now, to: old, identities: []),
            .window(from: now, to: now, identities: Array(repeating: identity, count: 9)),
            .processes(at: Date(timeIntervalSince1970: .infinity)),
            .machineRow(at: Date(timeIntervalSince1970: .nan)),
            .search(from: now, to: now, query: String(repeating: "a", count: 201)),
            .pair(proof: Data(), name: "x"),
        ] { XCTAssertFalse(call.isValid) }
    }

    func testUnknownMetricFromANewerVersionIsSkipped() throws {
        let json = """
            {"date":1,"duration":0,"weight":1,"startsNewRun":false,
             "values":{"cpu":5,"notInventedYet":9}}
            """
        let point = try JSONDecoder().decode(ExplorerProcessPoint.self, from: Data(json.utf8))
        XCTAssertEqual(point.values, [.cpu: 5])
        XCTAssertEqual(point.maxima, [.cpu: 5])
    }

    func testAnUnknownKindOfAlertIsLeftOut() throws {
        var status = RemoteStatus(
            name: "A", chip: "", systemVersion: "", appVersion: "", time: Date(),
            hasHistory: true, isRecording: true, machineInterval: .nan, processInterval: -4,
            unreadableProcesses: 0, system: nil, alerts: [])
        XCTAssertEqual(status.cleaned().machineInterval, 15)
        XCTAssertEqual(status.cleaned().processInterval, 60)
        status.machineInterval = 10
        status.alerts = [
            Alert(kind: .highCPU, title: "One", body: "", date: Date()),
            Alert(kind: .highGPU, title: "Two", body: "", date: Date()),
        ]
        let text = String(decoding: try JSONEncoder().encode(status), as: UTF8.self)
            .replacingOccurrences(of: "highGPU", with: "notInventedYet")
        let back = try JSONDecoder().decode(RemoteStatus.self, from: Data(text.utf8))
        XCTAssertEqual(back.alerts.map(\.title), ["One"])
    }

    func testNamesCannotCarryControlOrDirectionCharacters() {
        XCTAssertEqual(RemoteText.name("a\u{1b}[31m\u{202e}b\n"), "a [31m b")
        XCTAssertEqual(RemoteText.name("\n\t"), "Mac")
        XCTAssertEqual(RemoteText.name(String(repeating: "x", count: 500)).count, 60)
    }
}

/// A real host and real clients over this Mac's loopback address.
final class RemoteConnectionTests: XCTestCase {
    private final class Log: @unchecked Sendable {
        private let lock = NSLock()
        private var items: [RemoteHost.Event] = []
        private var calls = 0
        func add(_ event: RemoteHost.Event) { lock.withLock { items.append(event) } }
        func called() { lock.withLock { calls += 1 } }
        var events: [RemoteHost.Event] { lock.withLock { items } }
        var callCount: Int { lock.withLock { calls } }
        var port: UInt16? {
            events.lazy.compactMap {
                if case .state(.listening(let port)) = $0 { return port } else { return nil }
            }.last
        }
        var viewers: [PairedViewer] {
            events.compactMap {
                if case .paired(let viewer) = $0 { return viewer } else { return nil }
            }
        }
        var connected: Set<Fingerprint> {
            events.compactMap {
                if case .connected(let set) = $0 { return set } else { return nil }
            }
            .last ?? []
        }
    }

    private static func status() -> RemoteStatus {
        RemoteStatus(
            name: "Studio\u{7}", chip: "Apple M9", systemVersion: "27.0", appVersion: "3.0",
            time: Date(), hasHistory: true, isRecording: true, machineInterval: 10,
            processInterval: 60, unreadableProcesses: 0, system: nil, alerts: [])
    }

    private let hostIdentity = try! RemoteIdentity.generate()
    private let viewerIdentity = try! RemoteIdentity.generate()
    private let loopback = NetworkAddress("127.0.0.1")!
    private var hosts: [RemoteHost] = []

    override func tearDown() {
        hosts.forEach { $0.stop() }
        hosts = []
    }

    private func wait(_ what: String, until condition: @escaping () -> Bool) async {
        for _ in 0..<500 where !condition() { try? await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(condition(), what)
    }

    private func startHost(
        rules: [String] = ["127.0.0.1"], viewers: [PairedViewer] = [],
        limits: RemoteHost.Limits = .init(), port: UInt16 = 48_200,
        answer: RemoteHost.Answer? = nil
    ) async throws -> (RemoteHost, Log, UInt16) {
        let log = Log()
        let host = RemoteHost(
            identity: hostIdentity, limits: limits,
            answer: answer ?? { call, _, reply in
                log.called()
                switch call {
                case .status: reply(.status(Self.status()))
                case .search: reply(.search([]))
                default: reply(.failed(.historyUnavailable))
                }
            }, onEvent: { log.add($0) })
        hosts.append(host)
        host.start(port: port, rules: try rules.map { try AddressRule($0) }, viewers: viewers)
        await wait("listening") { log.port != nil }
        return (host, log, try XCTUnwrap(log.port))
    }

    private func viewer() -> PairedViewer {
        PairedViewer(fingerprint: viewerIdentity.fingerprint, name: "Viewer", pairedAt: Date())
    }

    private func mac(port: UInt16, fingerprint: Fingerprint? = nil) throws -> PairedMac {
        PairedMac(
            code: PairingCode(
                fingerprint: fingerprint ?? hostIdentity.fingerprint, port: port,
                addresses: [loopback], hostName: ""),
            status: Self.status(), workingAddress: nil)
    }

    private func assertRefused(
        _ mac: PairedMac, as identity: RemoteIdentity, _ message: String,
        file: StaticString = #filePath, line: UInt = #line
    ) async {
        do {
            let client = try await RemoteClient.connect(to: mac, identity: identity)
            _ = try await client.send(.status, timeout: 5)
            XCTFail(message, file: file, line: line)
        } catch {
            XCTAssertEqual(
                error as? RemoteConnectionError, .refused, message, file: file, line: line)
        }
    }

    func testPairingThenAskingThenAskingAgainLater() async throws {
        let (host, log, port) = try await startHost()
        let code = host.openPairing(port: port, addresses: [loopback], hostName: "")
        let (mac, client, status) = try await RemoteClient.pair(
            try PairingCode(code.text), identity: viewerIdentity, name: "Office\nMacBook")
        XCTAssertEqual(status.name, "Studio")
        XCTAssertEqual(log.viewers.map(\.name), ["Office MacBook"])
        guard case .search = try await client.send(.search(from: Date(), to: Date(), query: ""))
        else { return XCTFail("wrong reply") }
        await wait("connected") { log.connected == [self.viewerIdentity.fingerprint] }
        client.close()
        await wait("gone") { log.connected.isEmpty }

        let again = try await RemoteClient.connect(to: mac, identity: viewerIdentity)
        guard case .status = try await again.send(.status) else { return XCTFail("wrong reply") }
    }

    func testStrangersAreRefusedBeforeAnyRequestIsAnswered() async throws {
        let (_, log, port) = try await startHost(viewers: [viewer()])
        await assertRefused(try mac(port: port), as: try .generate(), "unknown certificate")
        XCTAssertEqual(log.callCount, 0)
    }

    func testAddressNotOnTheListIsRefused() async throws {
        let (_, log, port) = try await startHost(rules: ["192.168.250.0/24"], viewers: [viewer()])
        await assertRefused(try mac(port: port), as: viewerIdentity, "address not allowed")
        XCTAssertEqual(log.callCount, 0)
        XCTAssertTrue(log.connected.isEmpty)
    }

    func testViewerRefusesAMacWithAnotherCertificate() async throws {
        let (_, log, port) = try await startHost(viewers: [viewer()])
        let expected = try RemoteIdentity.generate().fingerprint
        await assertRefused(
            try mac(port: port, fingerprint: expected), as: viewerIdentity, "wrong Mac")
        XCTAssertEqual(log.callCount, 0)
    }

    func testACodeWorksOnce() async throws {
        let (host, log, port) = try await startHost()
        let code = host.openPairing(port: port, addresses: [loopback], hostName: "")
        let first = try await RemoteClient.pair(code, identity: viewerIdentity, name: "One")
        do {
            _ = try await RemoteClient.pair(code, identity: try .generate(), name: "Two")
            XCTFail("the code worked twice")
        } catch { XCTAssertEqual(error as? RemoteConnectionError, .codeExpired) }
        XCTAssertEqual(log.viewers.count, 1)
        first.client.close()
    }

    func testWrongSecretsPairNobodyAndLeaveTheCodeOpen() async throws {
        var limits = RemoteHost.Limits()
        limits.arrivals = 1000
        let (host, log, port) = try await startHost(limits: limits)
        let real = host.openPairing(port: port, addresses: [loopback], hostName: "")
        let guess = PairingCode(
            fingerprint: real.fingerprint, port: port, addresses: [loopback], hostName: "")
        for _ in 0..<120 {
            do {
                _ = try await RemoteClient.pair(guess, identity: viewerIdentity, name: "Guess")
                XCTFail("a wrong secret was accepted")
            } catch { XCTAssertEqual(error as? RemoteConnectionError, .codeExpired) }
        }
        XCTAssertTrue(log.viewers.isEmpty)
        _ = try await RemoteClient.pair(real, identity: viewerIdentity, name: "Real")
        await wait("paired") { log.viewers.count == 1 }
    }

    func testAStrangerCannotAskAnythingWhileACodeIsOpen() async throws {
        let (host, log, port) = try await startHost()
        _ = host.openPairing(port: port, addresses: [loopback], hostName: "")
        let client = try await RemoteClient.connect(
            to: try mac(port: port), identity: viewerIdentity)
        do {
            _ = try await client.send(.status, timeout: 5)
            XCTFail("answered a stranger")
        } catch { XCTAssertEqual(error as? RemoteFailure, .notPaired) }
        XCTAssertEqual(log.callCount, 0)
        XCTAssertTrue(log.connected.isEmpty)
    }

    func testRemovingAViewerEndsItsConnectionAndKeepsItOut() async throws {
        let (host, log, port) = try await startHost(viewers: [viewer()])
        let client = try await RemoteClient.connect(
            to: try mac(port: port), identity: viewerIdentity)
        _ = try await client.send(.status)
        host.update(rules: [try AddressRule("127.0.0.1")], viewers: [])
        await wait("dropped") { log.connected.isEmpty }
        do {
            _ = try await client.send(.status, timeout: 5)
            XCTFail("a removed viewer was answered")
        } catch { XCTAssertEqual(error as? RemoteConnectionError, .disconnected) }
        await assertRefused(try mac(port: port), as: viewerIdentity, "removed viewer")
    }

    func testNarrowingTheAddressesEndsConnections() async throws {
        let (host, log, port) = try await startHost(viewers: [viewer()])
        let client = try await RemoteClient.connect(
            to: try mac(port: port), identity: viewerIdentity)
        _ = try await client.send(.status)
        host.update(rules: [try AddressRule("10.0.0.0/8")], viewers: [viewer()])
        await wait("dropped") { log.connected.isEmpty }
        await assertRefused(try mac(port: port), as: viewerIdentity, "address removed")
    }

    func testOversizedAndMalformedMessagesEndTheConnection() async throws {
        let (_, log, port) = try await startHost(viewers: [viewer()])
        for bytes in [
            RemoteFrame.header(length: RemoteFrame.maximumRequest + 1, expanded: 0),
            RemoteFrame.header(length: 5, expanded: 0) + Data("hello".utf8),
            RemoteFrame.header(length: 2, expanded: 1 << 30) + Data("{}".utf8),
        ] {
            let queue = DispatchQueue(label: "raw")
            let connection = NWConnection(
                host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!,
                using: try RemoteTransport.parameters(identity: viewerIdentity, queue: queue) {
                    _ in true
                })
            let ended = expectation(description: "closed")
            connection.stateUpdateHandler = {
                guard case .ready = $0 else { return }
                connection.send(content: bytes, completion: .contentProcessed { _ in })
                connection.receive(minimumIncompleteLength: 1, maximumLength: 10) { data, _, _, _ in
                    XCTAssertNil(data)
                    ended.fulfill()
                }
            }
            connection.start(queue: queue)
            await fulfillment(of: [ended], timeout: 5)
            connection.cancel()
        }
        XCTAssertEqual(log.callCount, 0)
    }

    func testPlainAndOlderTLSConnectionsGetNowhere() async throws {
        let (_, log, port) = try await startHost(viewers: [viewer()])
        let old = NWProtocolTLS.Options()
        sec_protocol_options_set_max_tls_protocol_version(old.securityProtocolOptions, .TLSv12)
        sec_protocol_options_set_verify_block(
            old.securityProtocolOptions, { _, _, done in done(true) }, .global())
        for parameters in [NWParameters.tcp, NWParameters(tls: old)] {
            let connection = NWConnection(
                host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!, using: parameters)
            let ended = expectation(description: "ended")
            ended.assertForOverFulfill = false
            connection.stateUpdateHandler = {
                switch $0 {
                case .ready:
                    connection.send(
                        content: Data(repeating: 65, count: 64),
                        completion: .contentProcessed { _ in })
                    connection.receiveMessage { data, _, _, error in
                        // A TLS alert may come back; an answer may not.
                        XCTAssertLessThan(data?.count ?? 0, 16)
                        ended.fulfill()
                    }
                case .failed, .waiting: ended.fulfill()
                default: break
                }
            }
            connection.start(queue: .global())
            await fulfillment(of: [ended], timeout: 8)
            connection.cancel()
        }
        XCTAssertEqual(log.callCount, 0)
    }

    func testTheNextPortIsUsedWhenOneIsTaken() async throws {
        let (_, _, first) = try await startHost(port: 48_300)
        let (_, _, second) = try await startHost(port: first)
        XCTAssertGreaterThan(second, first)
    }

    func testRequestsBeyondTheRateAreSlowedNotDropped() async throws {
        var limits = RemoteHost.Limits()
        limits.burst = 2
        limits.requestsPerSecond = 10
        let (_, _, port) = try await startHost(viewers: [viewer()], limits: limits)
        let client = try await RemoteClient.connect(
            to: try mac(port: port), identity: viewerIdentity)
        let start = Date()
        for _ in 0..<7 { _ = try await client.send(.status) }
        XCTAssertGreaterThan(Date().timeIntervalSince(start), 0.35)
    }

    func testManyRequestsAtOnceAreAllAnswered() async throws {
        let (_, _, port) = try await startHost(viewers: [viewer()])
        let client = try await RemoteClient.connect(
            to: try mac(port: port), identity: viewerIdentity)
        let call = RemoteCall.search(from: Date(), to: Date(), query: "")
        try await withThrowingTaskGroup(of: Void.self) { group in
            for _ in 0..<40 { group.addTask { _ = try await client.send(call) } }
            try await group.waitForAll()
        }
    }

    func testAnAddressHoldingNoPlacesGetsInWhenTheOthersAreTaken() async throws {
        var limits = RemoteHost.Limits()
        limits.pending = 0
        let (_, _, port) = try await startHost(viewers: [viewer()], limits: limits)
        let client = try await RemoteClient.connect(
            to: try mac(port: port), identity: viewerIdentity)
        _ = try await client.send(.status)
    }

    func testReconnectingDoesNotResetTheRate() async throws {
        var limits = RemoteHost.Limits()
        limits.burst = 2
        limits.requestsPerSecond = 10
        let (_, _, port) = try await startHost(viewers: [viewer()], limits: limits)
        let start = Date()
        for _ in 0..<7 {
            let client = try await RemoteClient.connect(
                to: try mac(port: port), identity: viewerIdentity)
            _ = try await client.send(.status)
            client.close()
        }
        XCTAssertGreaterThan(Date().timeIntervalSince(start), 0.35)
    }

    func testAViewerReadsHistoryOneAtATimeAndItsReadsStopWhenItGoes() async throws {
        final class Work: @unchecked Sendable {
            let lock = NSLock()
            var open: [(RemoteTicket, @Sendable (RemoteReply) -> Void)] = []
            var count: Int { lock.withLock { open.count } }
        }
        let work = Work()
        let (_, _, port) = try await startHost(
            viewers: [viewer()],
            answer: { _, ticket, reply in work.lock.withLock { work.open.append((ticket, reply)) } }
        )
        let mac = try mac(port: port)
        let one = try await RemoteClient.connect(to: mac, identity: viewerIdentity)
        let two = try await RemoteClient.connect(to: mac, identity: viewerIdentity)
        let call = RemoteCall.search(from: Date(), to: Date(), query: "")
        let first = Task { try? await one.send(call) }
        await wait("first read") { work.count == 1 }
        let second = Task { try? await two.send(call) }
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(work.count, 1, "two reads ran at once")
        one.close()
        await wait("cancelled") { work.open[0].0.isCancelled }
        work.open[0].1(.failed(.failed))
        await wait("second read") { work.count == 2 }
        work.open[1].1(.search([]))
        guard case .search = await second.value else { return XCTFail("no answer") }
        _ = await first.value
        two.close()
    }

    func testAnAddressThatConnectsTooOftenIsTurnedAway() async throws {
        var limits = RemoteHost.Limits()
        limits.arrivals = 3
        limits.arrivalsPerSecond = 0.01
        let (_, _, port) = try await startHost(viewers: [viewer()], limits: limits)
        for _ in 0..<3 {
            let client = try await RemoteClient.connect(
                to: try mac(port: port), identity: viewerIdentity)
            _ = try await client.send(.status)
            client.close()
        }
        await assertRefused(try mac(port: port), as: viewerIdentity, "too many connections")
    }

    /// A Mac that sends whatever it is told to, once a request arrives.
    private func startRogue(sending bytes: Data, first: Bool) async throws -> (NWListener, UInt16) {
        let queue = DispatchQueue(label: "rogue")
        let listener = try NWListener(
            using: try RemoteTransport.parameters(identity: hostIdentity, queue: queue) { _ in true
            }
        )
        listener.newConnectionHandler = { connection in
            connection.stateUpdateHandler = {
                guard case .ready = $0 else { return }
                let send: @Sendable () -> Void = {
                    connection.send(content: bytes, completion: .contentProcessed { _ in })
                }
                if first { return send() }
                connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) {
                    _, _, _, _ in
                    send()
                }
            }
            connection.start(queue: queue)
        }
        let ready = expectation(description: "rogue ready")
        listener.stateUpdateHandler = { if case .ready = $0 { ready.fulfill() } }
        listener.start(queue: queue)
        await fulfillment(of: [ready], timeout: 5)
        return (listener, try XCTUnwrap(listener.port?.rawValue))
    }

    func testAViewerHangsUpOnAnswersItDidNotAskForOrThatAreTooLong() async throws {
        let mega = 1024 * 1024
        let cases: [(Data, Bool)] = [
            (RemoteFrame.header(length: 2 * mega, expanded: 0), false),
            (RemoteFrame.header(length: 1000, expanded: 90 * mega), false),
            (
                try RemoteFrame.encode(
                    RemoteResponse(id: 999, reply: .search([])), compress: false), false
            ),
            (
                try RemoteFrame.encode(
                    RemoteResponse(id: 1, reply: .status(Self.status())), compress: false), true
            ),
        ]
        for (index, item) in cases.enumerated() {
            let (listener, port) = try await startRogue(sending: item.0, first: item.1)
            defer { listener.cancel() }
            let start = Date()
            do {
                let client = try await RemoteClient.connect(
                    to: try mac(port: port), identity: viewerIdentity)
                if item.1 { try await Task.sleep(for: .milliseconds(300)) }
                _ = try await client.send(.status, timeout: 5)
                XCTFail("case \(index) was accepted")
            } catch {
                XCTAssertNotEqual(error as? RemoteConnectionError, .timedOut, "case \(index)")
            }
            XCTAssertLessThan(Date().timeIntervalSince(start), 4, "case \(index)")
        }
    }

    func testAnIdleConnectionIsClosed() async throws {
        var limits = RemoteHost.Limits()
        limits.idle = 1
        let (_, log, port) = try await startHost(viewers: [viewer()], limits: limits)
        let client = try await RemoteClient.connect(
            to: try mac(port: port), identity: viewerIdentity)
        _ = try await client.send(.status)
        for _ in 0..<90 where !log.connected.isEmpty {
            try? await Task.sleep(for: .milliseconds(100))
        }
        XCTAssertTrue(log.connected.isEmpty)
        client.close()
    }
}

final class RemoteChecksTests: XCTestCase {
    private static func sample(_ date: Date) -> SystemSample {
        SystemSample(
            timestamp: date, totalRAM: 1, free: 0, active: 0, inactive: 0, wired: 0,
            speculative: 0, compressed: 0, appMemory: 0, cachedFiles: 0, swapTotal: 0, swapUsed: 0,
            pressureLevel: .normal, pressurePercent: 0, pageIns: 0, pageOuts: 0, compressions: 0,
            decompressions: 0)
    }

    private func point(_ seconds: Double, width: Double = 0) -> SystemHistoryPoint {
        var point = SystemHistoryPoint(
            sample: Self.sample(Date(timeIntervalSince1970: seconds)))
        point.bucketDuration = width
        return point
    }

    func testRowsOutOfOrderOrWithImpossibleTimesAreDropped() {
        let base = 1_798_000_000.0
        let rows = [
            point(base), point(base - 5), point(.nan), point(.infinity), point(1e300),
            point(base + 1, width: -1), point(base + 2, width: .nan), point(base + 3, width: 1e9),
            point(base + 4), point(base + 4), point(base + 5, width: 60),
        ]
        let data = ExplorerWindowData(
            domain: Date(timeIntervalSince1970: base)...Date(timeIntervalSince1970: base + 9),
            granularity: .raw, system: rows, processes: [])
        guard case .window(let checked) = RemoteReply.window(data).checked() else {
            return XCTFail("wrong reply")
        }
        XCTAssertEqual(
            checked.system.map { $0.date.timeIntervalSince1970 - base }, [0, 4, 5])
    }

    func testALiveReadingWithAnImpossibleTimeIsDropped() {
        for seconds in [Double.nan, .infinity, -1e300, 1e300] {
            let sample = Self.sample(Date(timeIntervalSince1970: seconds))
            guard
                case .live(let live) = RemoteReply.live(.init(system: sample, processes: []))
                    .checked()
            else { return XCTFail("wrong reply") }
            XCTAssertNil(live.system)
        }
    }

    func testNumbersTooLargeToBeReadingsAreRefused() {
        for good in [
            #"{"a":123456789012345678,"b":1.5e-300,"c":"99999999999999999999","d":-1e17}"#,
            #"{"a\"1e99":0.1234567890123456789012}"#, "[]", "",
        ] { XCTAssertTrue(RemoteNumbers.areUsable(Data(good.utf8)), good) }
        for bad in ["[1e300]", "[1234567890123456789]", "[-1E+30]", #"{"a":"x","b":9e18}"#] {
            XCTAssertFalse(RemoteNumbers.areUsable(Data(bad.utf8)), bad)
        }
        // The decoder also reads these, in which the check would see nothing.
        for encoding in [String.Encoding.utf16LittleEndian, .utf16, .utf32LittleEndian] {
            let body = "[1e300]".data(using: encoding)!
            XCTAssertThrowsError(try RemoteFrame.decode([Double].self, body: body, expanded: 0))
        }
    }
}

final class ShareControlTests: XCTestCase {
    private func directory() throws -> URL {
        let url = URL(fileURLWithPath: "/tmp/mpm-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    private func ask(requirement: String?, app: String?) throws -> ShareAnswer {
        let directory = try directory()
        let server = ShareControlServer(directory: directory, requirement: requirement) {
            command, reply in
            XCTAssertEqual(command, .remove(name: "Office"))
            reply(
                .report(
                    ShareReport(
                        isSharing: true, port: 1, allowed: [], viewers: [], isRecording: true)))
        }
        server.start()
        defer { server.stop() }
        let path = ShareControl.path(in: directory)
        for _ in 0..<200 where !FileManager.default.fileExists(atPath: path) { usleep(10_000) }
        usleep(50_000)
        let mode = try FileManager.default.attributesOfItem(atPath: path)[.posixPermissions]
        XCTAssertEqual(mode as? Int, 0o600)
        return try ShareControl.send(
            .remove(name: "Office"), directory: directory, requirement: app)
    }

    func testAnswersOnlyACallerThatMeetsTheRequirement() throws {
        var code: SecCode?
        SecCodeCopySelf([], &code)
        var fixed: SecStaticCode?
        SecCodeCopyStaticCode(try XCTUnwrap(code), [], &fixed)
        var own: SecRequirement?
        SecCodeCopyDesignatedRequirement(try XCTUnwrap(fixed), [], &own)
        var text: CFString?
        SecRequirementCopyString(try XCTUnwrap(own), [], &text)
        let mine = try XCTUnwrap(text) as String
        for app in [nil, "identifier \"someone.else\" and anchor apple generic"] {
            XCTAssertThrowsError(try ask(requirement: mine, app: app)) {
                guard case ShareControl.Failure.notTheApp = $0 else { return XCTFail("\($0)") }
            }
        }
        guard case .report = try ask(requirement: mine, app: mine) else {
            return XCTFail("refused a caller that meets the requirement")
        }
        for requirement in [nil, "identifier \"someone.else\" and anchor apple generic"] {
            guard case .refused = try ask(requirement: requirement, app: mine) else {
                return XCTFail("answered a caller that does not meet the requirement")
            }
        }
    }

    func testSaysWhenTheAppIsNotRunning() throws {
        XCTAssertThrowsError(
            try ShareControl.send(.status, directory: try directory(), requirement: nil))
    }
}
