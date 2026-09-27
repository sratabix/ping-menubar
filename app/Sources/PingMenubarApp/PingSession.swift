import Foundation

struct ProbeOutcome: Equatable {
    var rtt: TimeInterval?
    var mode: ProbeMode
    var dnsFailing: Bool
    var address: String?
    var detail: String?
}

final class PingSession: @unchecked Sendable {
    struct Config: Equatable {
        var host: String
        var timeout: TimeInterval
        var tcpPort: UInt16
    }

    static let icmpPatience = 3
    static let icmpRetryCycles = 20

    var resolve: (String) -> Result<Endpoint, ProbeFailure> = Resolver.resolve
    var icmp: (Endpoint, UInt16, TimeInterval) -> Result<TimeInterval, ProbeFailure> = ICMPProbe.ping
    var tcp: (Endpoint, UInt16, TimeInterval) -> Result<TimeInterval, ProbeFailure> = TCPProbe.connect
    var spawn: (@escaping @Sendable () -> Void) -> Void = { DispatchQueue.global(qos: .utility).async(execute: $0) }

    private(set) var mode: ProbeMode = .icmp
    private var sequence: UInt16 = 0
    private var icmpFailures = 0
    private var cyclesSinceICMPRetry = 0
    private var cached: (host: String, endpoint: Endpoint)?
    private var lookup: Lookup?
    private var dnsFailing = false

    func reset() {
        mode = .icmp
        icmpFailures = 0
        cyclesSinceICMPRetry = 0
        cached = nil
        lookup = nil
        dnsFailing = false
    }

    func run(_ config: Config) -> ProbeOutcome {
        let known = cached.flatMap { $0.host == config.host ? $0.endpoint : nil }
        var endpoint: Endpoint
        switch resolve(config.host, within: known == nil ? config.timeout : 0) {
        case .some(.success(let resolved)):
            dnsFailing = false
            endpoint = resolved
            cached = (config.host, resolved)
        case .some(.failure(let failure)):
            dnsFailing = true
            guard let known else {
                return ProbeOutcome(rtt: nil, mode: mode, dnsFailing: true, address: nil, detail: describe(failure))
            }
            endpoint = known
        case .none:
            guard let known else {
                dnsFailing = true
                return ProbeOutcome(
                    rtt: nil, mode: mode, dnsFailing: true, address: nil, detail: describe(.dns("lookup timed out")))
            }
            endpoint = known
        }

        sequence &+= 1
        var detail: String?

        if mode == .tcp {
            cyclesSinceICMPRetry += 1
            if cyclesSinceICMPRetry >= Self.icmpRetryCycles {
                cyclesSinceICMPRetry = 0
                if case .success(let rtt) = icmp(endpoint, sequence, config.timeout) {
                    mode = .icmp
                    icmpFailures = 0
                    return ProbeOutcome(
                        rtt: rtt, mode: .icmp, dnsFailing: dnsFailing, address: endpoint.text, detail: nil)
                }
            }
        } else {
            switch icmp(endpoint, sequence, config.timeout) {
            case .success(let rtt):
                icmpFailures = 0
                return ProbeOutcome(rtt: rtt, mode: .icmp, dnsFailing: dnsFailing, address: endpoint.text, detail: nil)
            case .failure(let failure):
                icmpFailures += 1
                detail = describe(failure)
                let blocked = icmpFailures >= Self.icmpPatience || isFatal(failure)
                guard blocked else {
                    return ProbeOutcome(
                        rtt: nil, mode: .icmp, dnsFailing: dnsFailing, address: endpoint.text, detail: detail)
                }
            }
        }

        switch tcp(endpoint, config.tcpPort, config.timeout) {
        case .success(let rtt):
            if mode == .icmp {
                mode = .tcp
                cyclesSinceICMPRetry = 0
            }
            return ProbeOutcome(rtt: rtt, mode: .tcp, dnsFailing: dnsFailing, address: endpoint.text, detail: nil)
        case .failure(let failure):
            return ProbeOutcome(
                rtt: nil,
                mode: mode,
                dnsFailing: dnsFailing,
                address: endpoint.text,
                detail: detail ?? describe(failure)
            )
        }
    }

    private func resolve(_ host: String, within timeout: TimeInterval) -> Result<Endpoint, ProbeFailure>? {
        let current =
            lookup.flatMap { $0.host == host ? $0 : nil } ?? Lookup(host: host, resolve: resolve, spawn: spawn)
        lookup = current
        guard let result = current.wait(timeout) else { return nil }
        lookup = nil
        return result
    }

    private func isFatal(_ failure: ProbeFailure) -> Bool {
        switch failure {
        case .socket, .unreachable: return true
        case .timeout, .dns: return false
        }
    }

    private func describe(_ failure: ProbeFailure) -> String {
        switch failure {
        case .dns(let message): return "DNS: \(message)"
        case .unreachable(let message): return message
        case .socket(let message): return message
        case .timeout: return "timed out"
        }
    }
}

private final class Lookup: @unchecked Sendable {
    let host: String
    private let group = DispatchGroup()
    private var result: Result<Endpoint, ProbeFailure>?

    init(
        host: String,
        resolve: @escaping (String) -> Result<Endpoint, ProbeFailure>,
        spawn: (@escaping @Sendable () -> Void) -> Void
    ) {
        self.host = host
        group.enter()
        let work = UncheckedSendable(resolve)
        spawn { [self] in
            result = work.value(host)
            group.leave()
        }
    }

    func wait(_ timeout: TimeInterval) -> Result<Endpoint, ProbeFailure>? {
        guard group.wait(timeout: .now() + max(timeout, 0)) == .success else { return nil }
        return result
    }
}

private struct UncheckedSendable<Value>: @unchecked Sendable {
    let value: Value
    init(_ value: Value) { self.value = value }
}
