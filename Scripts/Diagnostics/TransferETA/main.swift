// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

// @types

private struct Check {
// @predicate

// @status

    func read(_ snapshot: LTTorrentSnapshot) -> [String] {
// @metrics
        let sample = /*@sample*/
        let encoded = try! JSONEncoder().encode(sample)
        let fields = try! JSONDecoder().decode([String: Int64].self, from: encoded)
        precondition(snapshot.isMember(of: LTTorrentSnapshot.self) && status == .downloading)
        precondition(metrics.seeds == 2 && metrics.peers == 3 && metrics.uploadSpeedBytesPerSecond == 37)
        precondition(sample.connectedSeeds == 2 && sample.connectedLeechers == 3)
        precondition(sample.trackerSeeds == 7 && sample.trackerLeechers == 11)
        precondition(sample.payloadDownloadedBytes == 4_294_967_305 && sample.payloadUploadBytesPerSecond == 37)
        let exact = snapshot.etaSeconds.flatMap { Int(exactly: $0.int64Value) }
        let remaining: Int64? = sample.selectedRemainingBytes
        return [
            String(metrics.downloadSpeedBytesPerSecond), String(sample.payloadDownloadBytesPerSecond),
            String(snapshot.selectedRemainingBytes), number(remaining), number(fields["selectedRemainingBytes"]),
            number(snapshot.etaSeconds?.intValue), number(snapshot.etaSeconds?.int64Value), number(exact),
            number(metrics.etaSeconds), category(metrics.etaSeconds, .simplified),
            category(metrics.etaSeconds, .detailed), Self.isNearCompletion(metrics) ? "1" : "0"
        ]
    }

    private func category(_ seconds: Int?, _ mode: MetricsPresentationMode) -> String {
        guard let seconds else { return "-" }
        switch MetricsDisplayRules.rules(for: mode).etaValue(seconds) {
        case .seconds(let n): return "s\(n)"
        case .minutes(let n): return "m\(n)"
        case .hours(let n): return "h\(n)"
        case .days(let n): return "d\(n)"
        case .week: return "week"
        case .overAWeek: return "over"
        }
    }
}

private func number<T: FixedWidthInteger>(_ value: T?) -> String {
    value.map { String($0) } ?? "-"
}

precondition(Int.bitWidth == 64)
while let line = readLine() {
    let f = line.split(separator: "\t", omittingEmptySubsequences: false)
    precondition(f.count == 5)
    var e = ETAEvidence()
    let snapshot = ETARead(Int64(f[1])!, Int64(f[2])!, Int32(f[3])!, Int32(f[4])!, &e)
    let native = [
        String(f[0]), String(e.wanted), String(e.done),
        e.hasCalculation ? number(e.hasRaw ? e.raw : nil) : "unavailable",
        number(e.hasBox ? e.boxed : nil), number(e.hasStored ? e.stored : nil)
    ]
    print((native + Check().read(snapshot)).joined(separator: "\t"))
}
