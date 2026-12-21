// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import Foundation

// Standalone JSON Lines transport. No policy, expected answers or entrypoint
// from the app are linked. The model only sees the input and compiler facts.
private struct Trial: Codable {
    struct BuildLabel: Codable {
        let name: String
        let swiftDebug: Bool
        let optimized: Bool
    }

    let version: String
    let ordinal: Int
    let caseID: String
    let build: BuildLabel
    let input: LaunchDecision.Input
    let continuity: LaunchDecision.Continuity
}

private struct Line: Decodable {
    let key: String
    let trial: Trial
}

private struct CompilerFacts: Encodable {
    #if DEBUG
    let swiftDebug = true
    #else
    let swiftDebug = false
    #endif

    // The three audited swiftc commands use default assertion settings.
    // This distinguishes -Onone from -O here, not arbitrary build flags.
    let assertions: Bool = {
        var enabled = false
        assert({
            enabled = true
            return true
        }())
        return enabled
    }()
}

private struct Report: Encodable {
    struct Profile: Encodable {
        let kind: String
        let id: String
        let generation: Int
    }

    let outcome: String
    let barrier: String
    let reason: String
    let steps: [String]
    let mask: String
    let intent: String
    let role: String
    let profile: Profile
    let allowed: [String]
    let required: [String]
    let forbidden: [String]

    init(_ result: LaunchDecision) {
        outcome = result.outcome.rawValue
        steps = result.steps.map(\.rawValue)
        barrier = steps.last ?? ""
        reason = result.reason.rawValue
        mask = result.recognition?.mask ?? "----"
        intent = result.recognition?.intent.rawValue ?? "unchecked"
        role = result.role?.rawValue ?? "none"
        profile = Profile(kind: result.profileKind.rawValue, id: result.profile?.id ?? "",
                          generation: result.profile?.generation ?? 0)
        allowed = result.allowed.map(\.rawValue)
        required = result.required.map(\.rawValue)
        forbidden = result.forbidden.map(\.rawValue)
    }
}

private struct Output: Encodable {
    let key: String
    let trial: Trial
    let compiled: CompilerFacts
    let decision: Report
}

private func run() {
    let decoder = JSONDecoder()
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
    let compiled = CompilerFacts()
    let build = LaunchDecision.Build(swiftDebug: compiled.swiftDebug, optimized: !compiled.assertions)
    var ordinal = 0
    while let line = readLine() {
        ordinal += 1
        do {
            let input = try decoder.decode(Line.self, from: Data(line.utf8))
            let result = LaunchDecision.decide(input.trial.input, build: build)
            let report = Report(result.continuing(input.trial.continuity))
            let output = Output(key: input.key, trial: input.trial, compiled: compiled, decision: report)
            print(String(decoding: try encoder.encode(output), as: UTF8.self))
        } catch {
            FileHandle.standardError.write(Data("Invalid model record at row \(ordinal)\n".utf8))
            exit(1)
        }
    }
}

run()
