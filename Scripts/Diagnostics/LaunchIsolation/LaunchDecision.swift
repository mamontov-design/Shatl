// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

/// Pure launch policy. The caller supplies independent facts, never a role
/// inferred from the environment. No process, profile or service is opened here.
nonisolated struct LaunchDecision: Sendable {
    enum Product: String, Sendable {
        case release, dailyDebug, privateDebug
        case host, measurementHost, uiApp, uiRunner, preview, playground, bench, localPair, helper

        var requiresX: Bool { self == .host || self == .measurementHost || self == .uiRunner }
        var requiresPair: Bool { self == .host || self == .measurementHost || self == .uiApp || self == .localPair }
    }

    struct Build: Sendable {
        let swiftDebug: Bool
        let optimized: Bool
    }

    struct Parameter: Codable, Sendable {
        enum Source: String, Codable, Sendable { case plan, injection, run, argument, runner }

        let name: String
        let value: String
        let source: Source
    }

    struct Identity: Codable, Sendable {
        let id: String
        let generation: Int
    }

    /// These are results of independent checks, including both directions
    /// of the registration. A matching name is never evidence of ownership.
    struct Profile: Codable, Sendable {
        enum Directory: String, Codable, Sendable {
            case owned, parent, otherOwner, mode, symlink, lockAlias, device, replaced, ordinary, sibling, unverified
        }
        enum Domain: String, Codable, Sendable { case privateDomain, unavailable, shared, ordinary, factoryNil = "nil" }
        enum Readback: String, Codable, Sendable { case own, argument, global, app, registration, other, missing }

        let root: String
        let suite: String
        let expected: Identity
        let rootBinding: Identity
        let suiteBinding: Identity
        let directory: Directory
        let domain: Domain
        let readback: Readback
    }

    struct Request: Codable, Sendable {
        let phase: String
        let instance: String
        let owner: String
    }

    /// Evidence about the requested entry, not a mechanism for issuing,
    /// authenticating or consuming a real permit.
    struct Permit: Codable, Sendable {
        enum State: String, Codable, Sendable { case fresh, missing, spent, expired, revoked }

        let state: State
        let product: String
        let phase: String
        let instance: String
        let owner: String
        let profile: Identity?
    }

    struct Input: Codable, Sendable {
        enum Carrier: String, Codable, Sendable {
            case verified, unknown, provenance, assignment, flagsMismatch, contents, planMismatch
            case signature, rights, isolation, phase, reused
        }
        enum Snapshot: String, Codable, Sendable { case complete, incomplete, undecodable, ambiguous }
        enum Delivery: String, Codable, Sendable { case verified, missing, incompatible, unknownOrigin }
        enum Route: String, Codable, Sendable { case confirmed, unverified }

        let carrier: Carrier
        let products: [String]
        let clangDebug: Bool
        let snapshot: Snapshot
        let delivery: Delivery
        let listed: [Parameter]
        let seen: [Parameter]
        let configuration: String
        let profile: Profile
        let request: Request
        let route: Route
        let permit: Permit
    }

    enum Outcome: String, Sendable { case rejected, deferred, admitted, withdrawn }
    enum Continuity: String, Codable, Sendable { case valid, changed, revoked }
    enum Stage: String, Sendable {
        case carrier, product, snapshot, flags, combination, assignment, configuration
        case pair, binding, permit, commit, continuation
    }

    enum Reason: String, Error, Sendable {
        case unverifiedCarrier, invalidProvenance, externalProduct, externalFlags, externalContents
        case externalPlan, externalSignature, externalRights, externalIsolation, externalPhase, externalReplay
        case missingProduct, multipleProducts, unknownProduct, inconsistentFlags, hostWithoutDebug, wrongBuild
        case ordinaryRelease, ignoredBench, releaseOutsideScope, dailyDebug, debugOutsideScope, privateDebugOutsideScope
        case incompleteSnapshot, undecodableBytes, ambiguousInput, missingDelivery, wrongDelivery, unverifiedSource
        case duplicateKey, conflictingValues, unexpectedInput, originMismatch, inventoryMismatch
        case invalidB, invalidP, invalidG, multipleIntents, benchProfileConflict, previewProfileConflict
        case playgroundProfileConflict, missingX, foreignRole, unexpectedProfile, unconfirmedX
        case missingPair, missingRoot, missingSuite, emptyRoot, emptySuite, rootMismatch, suiteMismatch
        case invalidRegistration, foreignBinding, unsafeParent, wrongOwner, wrongPermissions, symlink
        case hardLinkedLock, differentDevice, changedObject, workingRoot, siblingRoot, unknownDirectory
        case staleGeneration, domainUnavailable, factoryNil, sharedDomain, workingDomain, readbackMismatch
        case routeUnconfirmed, missingPermit, spentPermit, expiredPermit, revokedPermit, wrongPurpose
        case wrongPhase, wrongInstance, wrongPrincipal, wrongProfile, wrongGeneration
        case confirmed, environmentChanged, permissionRevoked
    }

    enum Intent: String, Sendable { case plain, xctest, bench, preview, playground, conflict }

    struct Recognition: Sendable {
        let mask: String
        let intent: Intent
    }

    enum Action: String, CaseIterable, Sendable {
        case control, inertStore, measure, scenarioLock, scenarioStore, scenarioStartup, doubles
        case driveScenario, render, simulateList, ownReport, localModels, assignedProbe
        case workingSession, workingLock, handoff, standardDefaults, userAppearance, liveBootstrap
        case engine, network, updates, notifications, telemetry, preventSleep, terminateApp
        case workingLog, externalExport
    }

    /// Obligations of the selected scenario, not observations of side effects.
    enum Event: String, Sendable {
        case bindMemory, prepareInertStore, prepareMeasurement
        case bindScenario, takeScenarioLock, prepareScenarioStore, startDoubles
        case selectAssignedApp, preparePreview, preparePlayground, prepareListSimulation
        case bindPair, prepareLocalModels, selectAssignedResource, stop
    }

    enum ProfileKind: String, Sendable { case none, memory, scenario, pair }

    let outcome: Outcome
    let reason: Reason
    let steps: [Stage]
    let recognition: Recognition?
    let role: Product?
    let profileKind: ProfileKind
    let profile: Identity?
    let allowed: [Action]
    let required: [Event]

    var forbidden: [Action] { Action.allCases.filter { !allowed.contains($0) } }

    /// Recognition deliberately has no profile, product or authorization result.
    static func recognize(
        bench: String?, xctest: String?, preview: String?, playground: String?
    ) -> Result<Recognition, Reason> {
        func flag(_ value: String?) -> Bool? {
            switch value {
            case nil, "0": false
            case "1": true
            default: nil
            }
        }

        guard let b = flag(bench) else { return .failure(.invalidB) }
        guard let p = flag(preview) else { return .failure(.invalidP) }
        guard let g = flag(playground) else { return .failure(.invalidG) }
        let signs: [(Bool, Intent)] = [(b, .bench), (xctest != nil, .xctest), (p, .preview), (g, .playground)]
        let mask = signs.map { $0.0 ? "1" : "0" }.joined()
        let active = signs.compactMap { $0.0 ? $0.1 : nil }
        return .success(Recognition(mask: mask, intent: active.count > 1 ? .conflict : active.first ?? .plain))
    }

    static func decide(_ input: Input, build: Build) -> LaunchDecision {
        var evaluation = Evaluation()
        return evaluation.evaluate(input, build: build)
    }

    /// Loss of a prerequisite never re-runs recognition or acquires another role.
    func continuing(_ evidence: Continuity) -> LaunchDecision {
        guard outcome == .admitted, evidence != .valid else { return self }
        return LaunchDecision(
            outcome: .withdrawn, reason: evidence == .changed ? .environmentChanged : .permissionRevoked,
            steps: steps + [.continuation], recognition: recognition, role: role,
            profileKind: profileKind, profile: profile, allowed: [], required: [.stop]
        )
    }

    private init(
        outcome: Outcome, reason: Reason, steps: [Stage], recognition: Recognition?,
        role: Product? = nil, profileKind: ProfileKind = .none, profile: Identity? = nil,
        allowed: [Action] = [], required: [Event] = []
    ) {
        self.outcome = outcome
        self.reason = reason
        self.steps = steps
        self.recognition = recognition
        self.role = role
        self.profileKind = profileKind
        self.profile = profile
        self.allowed = allowed
        self.required = required
    }

    // MARK: - Ordered checks

    private enum Key {
        static let bench = "SHATL_PERFORMANCE_BENCH"
        static let xctest = "XCTestConfigurationFilePath"
        static let preview = "XCODE_RUNNING_FOR_PREVIEWS"
        static let playground = "XCODE_RUNNING_FOR_PLAYGROUNDS"
        static let root = "SHATL_TEST_STORAGE_ROOT"
        static let suite = "SHATL_TEST_USER_DEFAULTS_SUITE"
    }

    private struct Evaluation {
        var steps: [Stage] = []
        var recognition: Recognition?

        func stop(_ reason: Reason, _ outcome: Outcome = .rejected) -> LaunchDecision {
            LaunchDecision(outcome: outcome, reason: reason, steps: steps, recognition: recognition)
        }

        mutating func evaluate(_ input: Input, build: Build) -> LaunchDecision {
            steps.append(.carrier)
            if let reason = carrierFailure(input.carrier) { return stop(reason) }

            steps.append(.product)
            guard let name = input.products.first else { return stop(.missingProduct) }
            guard input.products.count == 1 else { return stop(.multipleProducts) }
            guard let product = Product(rawValue: name) else { return stop(.unknownProduct) }
            guard build.swiftDebug == input.clangDebug else { return stop(.inconsistentFlags) }
            if product == .release {
                guard !build.swiftDebug, build.optimized else { return stop(.wrongBuild) }
                // The special-role policy cannot choose storage or start an ordinary product.
                if input.seen.isEmpty { return stop(.ordinaryRelease, .deferred) }
                if input.seen.count == 1, input.seen.first?.name == Key.bench {
                    return stop(.ignoredBench, .deferred)
                }
                return stop(.releaseOutsideScope, .deferred)
            }
            if !build.swiftDebug {
                return stop(product == .host || product == .measurementHost ? .hostWithoutDebug : .wrongBuild)
            }
            if (product == .host && build.optimized) || (product == .measurementHost && !build.optimized) {
                return stop(.wrongBuild)
            }

            steps.append(.snapshot)
            let values: [String: String]
            do {
                values = try inventory(input, for: product)
            } catch {
                return stop(error)
            }

            steps.append(.flags)
            let x = values[Key.xctest], root = values[Key.root], suite = values[Key.suite]
            let hasProfile = root != nil || suite != nil
            let intent: Intent
            switch recognize(bench: values[Key.bench], xctest: x, preview: values[Key.preview],
                             playground: values[Key.playground]) {
            case .failure(let error): return stop(error)
            case .success(let result):
                recognition = result
                intent = result.intent
            }

            steps.append(.combination)
            switch intent {
            case .conflict: return stop(.multipleIntents)
            case .bench where hasProfile: return stop(.benchProfileConflict)
            case .preview where hasProfile: return stop(.previewProfileConflict)
            case .playground where hasProfile: return stop(.playgroundProfileConflict)
            default: break
            }

            steps.append(.assignment)
            switch product {
            case .host, .measurementHost, .uiRunner:
                if intent == .plain { return stop(.missingX) }
                guard intent == .xctest else { return stop(.foreignRole) }
                if product == .uiRunner && hasProfile { return stop(.unexpectedProfile) }
            case .preview:
                guard intent == .preview else { return stop(.foreignRole) }
            case .playground:
                guard intent == .playground else { return stop(.foreignRole) }
            case .bench:
                guard intent == .bench else { return stop(.foreignRole) }
            case .uiApp, .localPair, .privateDebug, .helper, .dailyDebug:
                guard intent == .plain else { return stop(.foreignRole) }
                if product == .helper && hasProfile { return stop(.unexpectedProfile) }
                if product == .dailyDebug { return stop(hasProfile ? .debugOutsideScope : .dailyDebug, .deferred) }
            case .release:
                return stop(.wrongBuild)
            }

            if product.requiresX {
                steps.append(.configuration)
                guard let x else { return stop(.missingX) }
                if !x.isEmpty && (!exact(x, input.configuration) || !absoluteName(x)) {
                    return stop(.unconfirmedX)
                }
            }
            if product.requiresPair || product == .privateDebug {
                steps.append(.pair)
                if let reason = pairFailure(root, suite, input.profile, allowRegisteredRoot: product == .privateDebug) {
                    return stop(reason)
                }
                steps.append(.binding)
                if let reason = bindingFailure(input.profile) { return stop(reason) }
                if product == .privateDebug { return stop(.privateDebugOutsideScope, .deferred) }
            }

            steps.append(.permit)
            if let reason = permitFailure(input, for: product) { return stop(reason) }
            return commit(product, request: input.request, profile: input.profile.expected)
        }

        func carrierFailure(_ carrier: Input.Carrier) -> Reason? {
            switch carrier {
            case .verified: nil
            case .unknown: .unverifiedCarrier
            case .provenance: .invalidProvenance
            case .assignment: .externalProduct
            case .flagsMismatch: .externalFlags
            case .contents: .externalContents
            case .planMismatch: .externalPlan
            case .signature: .externalSignature
            case .rights: .externalRights
            case .isolation: .externalIsolation
            case .phase: .externalPhase
            case .reused: .externalReplay
            }
        }

        // MARK: - Input integrity

        // Swift String equality allows canonically equivalent spellings. A
        // registration binds the exact bytes supplied by the trusted source.
        func exact(_ lhs: String, _ rhs: String) -> Bool {
            lhs.utf8.elementsEqual(rhs.utf8)
        }

        func inventory(_ input: Input, for product: Product) throws(Reason) -> [String: String] {
            switch input.snapshot {
            case .complete: break
            case .incomplete: throw .incompleteSnapshot
            case .undecodable: throw .undecodableBytes
            case .ambiguous: throw .ambiguousInput
            }
            switch input.delivery {
            case .verified: break
            case .missing: throw .missingDelivery
            case .incompatible: throw .wrongDelivery
            case .unknownOrigin: throw .unverifiedSource
            }

            func index(_ entries: [Parameter]) throws(Reason) -> [String: Parameter] {
                var result: [String: Parameter] = [:]
                for entry in entries {
                    guard entry.name.utf8.allSatisfy({ $0 < 128 }) else { throw .unexpectedInput }
                    if let previous = result[entry.name] {
                        throw exact(entry.value, previous.value) ? .duplicateKey : .conflictingValues
                    }
                    result[entry.name] = entry
                }
                return result
            }

            let listed = try index(input.listed)
            let seen = try index(input.seen)
            for item in input.seen {
                if let expected = listed[item.name], item.source != expected.source { throw .originMismatch }
            }
            for item in input.seen + input.listed {
                guard accepts(item, for: product), !item.value.utf8.contains(0) else { throw .unexpectedInput }
            }
            guard seen.count == listed.count else { throw .inventoryMismatch }
            for item in input.seen {
                guard let expected = listed[item.name], exact(item.value, expected.value) else {
                    throw .inventoryMismatch
                }
            }
            return seen.mapValues(\.value)
        }

        /// This is a projection of the launch inputs, not an allow-list for
        /// the entire process environment. Scenario arguments never prove consent.
        func accepts(_ item: Parameter, for product: Product) -> Bool {
            switch item.name {
            case Key.xctest:
                item.source == .injection
            case Key.bench, Key.preview, Key.playground:
                item.source == .plan || item.source == .run
            case Key.root, Key.suite:
                item.source == .plan || item.source == .runner
            case "SHATL_BENCH_SCENARIO":
                product == .bench && item.source == .plan
            case "-AppleLanguages", "-AppleLocale", "-mamontov.design.shatl.app-preferences",
                 "-mamontov.design.shatl.file-sharing-notice-accepted":
                product == .uiApp && item.source == .argument
            default:
                false
            }
        }

        // MARK: - Profile and entry evidence

        func absoluteName(_ value: String) -> Bool {
            guard value.hasPrefix("/"), !value.utf8.contains(0) else { return false }
            return value.dropFirst().split(separator: "/", omittingEmptySubsequences: false)
                .allSatisfy { !$0.isEmpty && $0 != "." && $0 != ".." }
        }

        func identifier(_ value: String) -> Bool {
            !value.isEmpty && !value.utf8.contains(0) && !value.contains(where: \.isWhitespace)
        }

        func pairFailure(
            _ root: String?, _ suite: String?, _ profile: Profile, allowRegisteredRoot: Bool
        ) -> Reason? {
            guard let root else { return suite == nil ? .missingPair : .missingRoot }
            if suite == nil && !allowRegisteredRoot { return .missingSuite }
            if root.isEmpty { return .emptyRoot }
            if suite?.isEmpty == true { return .emptySuite }
            guard exact(root, profile.root) else { return .rootMismatch }
            if let suite, !exact(suite, profile.suite) { return .suiteMismatch }
            return nil
        }

        func bindingFailure(_ profile: Profile) -> Reason? {
            let owner = profile.expected
            guard absoluteName(profile.root), identifier(profile.suite),
                  identifier(owner.id), owner.generation > 0 else { return .invalidRegistration }
            guard exact(owner.id, profile.rootBinding.id), exact(owner.id, profile.suiteBinding.id) else {
                return .foreignBinding
            }
            switch profile.directory {
            case .owned: break
            case .parent: return .unsafeParent
            case .otherOwner: return .wrongOwner
            case .mode: return .wrongPermissions
            case .symlink: return .symlink
            case .lockAlias: return .hardLinkedLock
            case .device: return .differentDevice
            case .replaced: return .changedObject
            case .ordinary: return .workingRoot
            case .sibling: return .siblingRoot
            case .unverified: return .unknownDirectory
            }
            guard profile.rootBinding.generation == owner.generation,
                  profile.suiteBinding.generation == owner.generation else { return .staleGeneration }
            switch profile.domain {
            case .privateDomain: break
            case .unavailable: return .domainUnavailable
            case .factoryNil: return .factoryNil
            case .shared: return .sharedDomain
            case .ordinary: return .workingDomain
            }
            return profile.readback == .own ? nil : .readbackMismatch
        }

        func permitFailure(_ input: Input, for product: Product) -> Reason? {
            guard input.route == .confirmed else { return .routeUnconfirmed }
            let request = input.request, permit = input.permit
            switch permit.state {
            case .fresh: break
            case .missing: return .missingPermit
            case .spent: return .spentPermit
            case .expired: return .expiredPermit
            case .revoked: return .revokedPermit
            }
            guard exact(product.rawValue, permit.product) else { return .wrongPurpose }
            let discovery = request.phase == "discover" && (product == .host || product == .measurementHost)
            guard (request.phase == "execute" || discovery), exact(request.phase, permit.phase) else {
                return .wrongPhase
            }
            guard identifier(request.instance), exact(request.instance, permit.instance) else { return .wrongInstance }
            guard identifier(request.owner), exact(request.owner, permit.owner) else { return .wrongPrincipal }
            if product.requiresPair {
                guard let binding = permit.profile, exact(binding.id, input.profile.expected.id) else {
                    return .wrongProfile
                }
                if binding.generation != input.profile.expected.generation { return .wrongGeneration }
            } else if permit.profile != nil {
                return .wrongProfile
            }
            return nil
        }

        func commit(_ product: Product, request: Request, profile: Identity) -> LaunchDecision {
            func select(_ kind: ProfileKind, _ allowed: [Action], _ required: [Event]) -> LaunchDecision {
                LaunchDecision(
                    outcome: .admitted, reason: .confirmed, steps: steps + [.commit], recognition: recognition,
                    role: product, profileKind: kind, profile: kind == .none ? nil : profile,
                    allowed: allowed, required: required
                )
            }

            switch product {
            case .host, .measurementHost:
                if request.phase == "discover" {
                    return select(.memory, [.control, .inertStore], [.bindMemory, .prepareInertStore])
                }
                if product == .measurementHost {
                    return select(.memory, [.control, .measure, .doubles, .ownReport], [.bindMemory, .prepareMeasurement])
                }
                return select(.memory, [.control, .inertStore, .doubles], [.bindMemory, .prepareInertStore])
            case .uiApp:
                return select(
                    .scenario, [.scenarioLock, .scenarioStore, .scenarioStartup, .doubles],
                    [.bindScenario, .takeScenarioLock, .prepareScenarioStore, .startDoubles]
                )
            case .uiRunner:
                return select(.none, [.driveScenario], [.selectAssignedApp])
            case .preview:
                return select(.none, [.render, .doubles], [.preparePreview])
            case .playground:
                return select(.none, [.render, .doubles], [.preparePlayground])
            case .bench:
                return select(.none, [.simulateList, .ownReport], [.prepareListSimulation])
            case .localPair:
                return select(.pair, [.localModels, .doubles], [.bindPair, .prepareLocalModels])
            case .helper:
                return select(.none, [.assignedProbe], [.selectAssignedResource])
            case .release, .dailyDebug, .privateDebug:
                return stop(.foreignRole)
            }
        }
    }
}
