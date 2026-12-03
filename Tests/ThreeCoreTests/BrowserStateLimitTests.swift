import Foundation
import Testing
@testable import ThreeCore

// Lists saved before the 1000-rule cap can hold up to 4000 rules, which can exceed Chrome's 1 MiB message limit.
// The host must still send a state Chrome accepts, so blocking never stops entirely.

private func focus(_ now: Date) -> RunningFocus {
    let session = Session(id: "s", taskId: "t", kind: .focus, plannedSeconds: 1500, startedAt: now, pausedAt: nil, pausedSeconds: 0,
                          endedAt: nil, endReason: nil, outcome: nil, focusRating: nil, note: nil, updatedAt: now)
    return RunningFocus(session: session, taskTitle: "😀" + String(repeating: "\"", count: 199), categoryColor: "#6E9BF2", strict: false)
}

private func longDomain(_ i: Int) throws -> BlockDomain {
    let label = String(repeating: "a", count: 63)
    let last = String(format: "%061d", i).replacingOccurrences(of: "0", with: "b")
    return try BlockDomain(parsing: [label, label, label, last].joined(separator: "."))
}

private func wireRules(_ frame: Data) throws -> [[String: String]] {
    var decoder = NativeMessageDecoder(limit: NativeMessaging.maxOutboundBytes)
    decoder.append(frame)
    let payload = try #require(try decoder.next())
    let wire = try #require(try JSONSerialization.jsonObject(with: payload) as? [String: Any])
    #expect(wire["type"] as? String == "state" && wire["active"] as? Bool == true)
    return try #require(wire["rules"] as? [[String: String]])
}

@Test func anOversizeLegacyListStillSendsAStateWithItsOldestRules() throws {
    let now = Date()
    let rules = try (0..<4000).map { i in
        BlockRule(id: UUID().uuidString, target: .domain(try longDomain(i)), enabled: true, createdAt: now)
    }
    let policy = BlockPolicy.evaluate(at: now, calendar: .current, rules: rules, windows: [], running: focus(now), exceptions: [])
    let state = BrowserState(policy)
    let frame = try state.frame(validUntil: now + NativeMessaging.lease)
    #expect(frame.count <= NativeMessaging.maxOutboundBytes + 4)
    let sent = try wireRules(frame)
    #expect(sent.count == state.rules.count && state.omittedRules == 4000 - sent.count)
    #expect(state.omittedRules > 0 && sent.count > 1000)
    // The oldest rules go first, so the same list always sends the same rules.
    #expect(sent.map { $0["id"]! } == rules.prefix(sent.count).map(\.id))
    #expect(BrowserState(policy) == state)
}

@Test func moreRulesThanTheExtensionAcceptsAreCappedAtItsLimit() throws {
    let now = Date()
    let rules = try (0..<(BrowserState.maxRules + 5)).map { i in
        BlockRule(id: UUID().uuidString, target: .domain(try BlockDomain(parsing: "s\(i).com")), enabled: true, createdAt: now)
    }
    let policy = BlockPolicy.evaluate(at: now, calendar: .current, rules: rules, windows: [], running: focus(now), exceptions: [])
    let state = BrowserState(policy)
    #expect(state.rules.count == BrowserState.maxRules && state.omittedRules == 5)
    #expect(try wireRules(state.frame(validUntil: now + NativeMessaging.lease)).count == BrowserState.maxRules)
}

@Test func anOrdinaryListOmitsNothing() throws {
    let now = Date()
    let rule = BlockRule(id: "R", target: .domain(try BlockDomain(parsing: "reddit.com")), enabled: true, createdAt: now)
    let policy = BlockPolicy.evaluate(at: now, calendar: .current, rules: [rule], windows: [], running: focus(now), exceptions: [])
    let state = BrowserState(policy)
    #expect(state.rules.map(\.id) == ["R"] && state.omittedRules == 0)
}
