import CryptoKit
import Darwin
import Foundation

enum DevicePatchService {
    static func apply(project: PatchProject) throws -> PatchTransactionReceipt {
        let bundleIDs = orderedBundleIdentifiers(in: project)
        return try withResolvedContainers(
            bundleIDs: bundleIDs,
            hints: targetParentHints(for: project)
        ) { roots in
            try PatchTransaction.apply(
                project: project,
                backupRoot: try PatchProjectLibrary.backupRootURL(),
                containerResolver: { bundleID in
                    guard let root = roots[bundleID] else {
                        throw PatchPackageError.targetAppUnavailable(bundleID)
                    }
                    return root
                }
            )
        }
    }

    static func inspectRestore(receipt: PatchTransactionReceipt) throws -> PatchRestoreInspection {
        let bundleIDs = try PatchTransaction.requiredBundleIdentifiers(for: receipt)
        let fingerprints = PatchTransaction.containerFingerprints(for: receipt)
        return try withResolvedContainers(
            bundleIDs: bundleIDs,
            preferredFingerprints: fingerprints
        ) { roots in
            try PatchTransaction.inspectRestore(
                receipt: receipt,
                containerResolver: { bundleID in
                    guard let root = roots[bundleID] else {
                        throw PatchPackageError.targetAppUnavailable(bundleID)
                    }
                    return root
                }
            )
        }
    }

    static func restore(
        receipt: PatchTransactionReceipt,
        allowChangedTargets: Bool = false
    ) throws {
        let bundleIDs = try PatchTransaction.requiredBundleIdentifiers(for: receipt)
        let fingerprints = PatchTransaction.containerFingerprints(for: receipt)
        try withResolvedContainers(
            bundleIDs: bundleIDs,
            preferredFingerprints: fingerprints
        ) { roots in
            try PatchTransaction.restore(
                receipt: receipt,
                allowChangedTargets: allowChangedTargets,
                containerResolver: { bundleID in
                    guard let root = roots[bundleID] else {
                        throw PatchPackageError.targetAppUnavailable(bundleID)
                    }
                    return root
                }
            )
        }
    }

    static func resetToAppliedState(
        receipt: PatchTransactionReceipt,
        project: PatchProject
    ) throws {
        let bundleIDs = try PatchTransaction.requiredBundleIdentifiers(for: receipt)
        let fingerprints = PatchTransaction.containerFingerprints(for: receipt)
        try withResolvedContainers(
            bundleIDs: bundleIDs,
            preferredFingerprints: fingerprints
        ) { roots in
            try PatchTransaction.resetToAppliedState(
                receipt: receipt,
                fallbackProject: project,
                containerResolver: { bundleID in
                    guard let root = roots[bundleID] else {
                        throw PatchPackageError.targetAppUnavailable(bundleID)
                    }
                    return root
                }
            )
        }
    }

    static func latestReceipt(projectID: UUID) -> PatchTransactionReceipt? {
        guard let backupRoot = try? PatchProjectLibrary.backupRootURL() else { return nil }
        return PatchTransaction.latestReceipt(projectID: projectID, backupRoot: backupRoot)
    }

    private static func orderedBundleIdentifiers(in project: PatchProject) -> [String] {
        project.allBundleIdentifiers
    }

    // MARK: Container selection

    private static func canonicalContainerPath(_ path: String) -> String {
        PatchPathValidator.canonicalFileURL(URL(fileURLWithPath: path, isDirectory: true)).path
    }

    /// Same value `PatchTransaction.containerFingerprint` stores in the journal.
    private static func containerFingerprint(_ path: String) -> Data {
        Data(SHA256.hash(data: Data(canonicalContainerPath(path).utf8)))
    }

    /// Relative folders the patch writes into (deepest first). A real game
    /// container already holds these folders; an empty duplicate container
    /// created by an earlier faulty lookup does not.
    private static func targetParentHints(for project: PatchProject) -> [String: [String]] {
        var hints: [String: [String]] = [:]
        func add(_ bundleID: String, _ relative: String) {
            guard !relative.isEmpty else { return }
            var list = hints[bundleID] ?? []
            if !list.contains(relative) {
                list.append(relative)
                hints[bundleID] = list
            }
        }
        for rule in project.rules {
            let parent = (rule.relativePath as NSString).deletingLastPathComponent
            if !parent.isEmpty { add(rule.bundleID, parent) }
        }
        for directory in project.directories {
            add(directory.bundleID, directory.relativePath)
        }
        for (bundleID, list) in hints {
            hints[bundleID] = list.sorted { $0.count > $1.count }
        }
        return hints
    }

    private struct Evidence {
        /// Paths that can only exist in the real, used container.
        let strong: [String]
        /// Nested target folders (not generic skeleton folders like Documents).
        let nested: [String]
    }

    private static func evidenceSpec(bundleID: String, hints: [String]) -> Evidence {
        let preferences = "Library/Preferences/\(bundleID).plist"
        var nested: [String] = []
        let skeleton: Set<String> = [
            "Documents", "Library", "Library/Caches", "Library/Preferences",
            "Library/Application Support", "tmp", "SystemData"
        ]
        for hint in hints where hint.contains("/") && !skeleton.contains(hint) {
            if !nested.contains(hint) { nested.append(hint) }
        }
        return Evidence(strong: [preferences], nested: nested)
    }

    private struct CandidateScore {
        let path: String
        let grant: Int64
        let evidence: Int
        let richness: Int
        let birth: Date
        let order: Int

        /// Combined officialness: real preferences / nested target folders
        /// plus how much app data the container actually holds.
        var strength: Int { evidence + richness }

        func isBetter(than other: CandidateScore) -> Bool {
            if strength != other.strength { return strength > other.strength }
            if richness != other.richness { return richness > other.richness }
            if birth != other.birth { return birth < other.birth }
            return order < other.order
        }
    }

    private static func birthDate(of path: String) -> Date {
        var info = stat()
        guard lstat(path, &info) == 0 else { return .distantFuture }
        let seconds = TimeInterval(info.st_birthtimespec.tv_sec)
            + TimeInterval(info.st_birthtimespec.tv_nsec) / 1_000_000_000
        return Date(timeIntervalSince1970: seconds)
    }

    private static func dataRichness(at rootPath: String) -> Int {
        let fileManager = FileManager.default
        var total = 0
        for sub in [
            "Documents", "Documents/contentcache", "Library",
            "Library/Preferences", "Library/Application Support",
            "Library/Caches", "tmp"
        ] {
            if let items = try? fileManager.contentsOfDirectory(atPath: rootPath + "/" + sub) {
                total += min(items.count, 40)
            }
        }
        return min(total, 160)
    }

    private static func scoreCandidate(
        _ candidate: String,
        grant: Int64,
        evidence: Evidence,
        order: Int
    ) -> CandidateScore {
        let fileManager = FileManager.default
        let rootPath = canonicalContainerPath(candidate)
        var score = 0
        for path in evidence.strong where fileManager.fileExists(atPath: rootPath + "/" + path) {
            // The app's own preferences plist is the definitive proof of the
            // real installed container; no empty duplicate ever has it.
            score += 2000
        }
        for path in evidence.nested where fileManager.fileExists(atPath: rootPath + "/" + path) {
            score += 10
        }
        return CandidateScore(
            path: candidate,
            grant: grant,
            evidence: score,
            richness: dataRichness(at: rootPath),
            birth: birthDate(of: rootPath),
            order: order
        )
    }

    /// Grants writable access to each candidate and scores how much of the
    /// app's real data it holds. Keeps only the best grant. A candidate with
    /// the app's preferences plist (evidence >= 100) is definitive and stops
    /// the scan immediately.
    private static func selectContainer(
        from candidates: [String],
        evidence: Evidence
    ) -> CandidateScore? {
        var best: CandidateScore?
        for (order, candidate) in candidates.enumerated() {
            let rootPath = canonicalContainerPath(candidate)
            let grant = ContainerStore.grantContainerAccess(rootPath, writable: true)
            let score = scoreCandidate(candidate, grant: grant, evidence: evidence, order: order)
            if let current = best {
                if score.isBetter(than: current) {
                    if current.grant >= 0 { SandboxAccess.release(current.grant) }
                    best = score
                } else if grant >= 0 {
                    SandboxAccess.release(grant)
                }
            } else {
                best = score
            }
            if score.evidence >= 2000 { break }
        }
        return best
    }

    /// Last-resort exhaustive scan of every app-data container on disk. Some
    /// old faulty lookups left the official container unregistered in the
    /// containermanager index / LaunchServices store while a duplicate keeps
    /// the bundle id. Scoring every container by the app's real files (prefs
    /// plist, target folders) finds the official one regardless of what the
    /// identifier maps say. Runs only when the normal candidate list produced
    /// no evidence at all, and the winner is persisted afterwards.
    private static func scanAllContainersForEvidence(
        evidence: Evidence
    ) -> CandidateScore? {
        let all = ContainerStore.allApplicationContainerPaths()
        guard !all.isEmpty else { return nil }
        log("patch: scanning \(all.count) app containers for official app data")

        let lock = NSLock()
        var best: CandidateScore?
        var bestGrant: Int64 = -1
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 6
        queue.qualityOfService = .userInitiated
        for (order, candidate) in all.enumerated() {
            queue.addOperation {
                let rootPath = canonicalContainerPath(candidate)
                let grant = ContainerStore.grantContainerAccess(rootPath, writable: true)
                let score = scoreCandidate(candidate, grant: -1, evidence: evidence, order: order)
                lock.lock()
                let wins = score.strength > 0 && (best == nil || score.isBetter(than: best!))
                if wins {
                    let previous = bestGrant
                    bestGrant = grant
                    best = score
                    lock.unlock()
                    if previous >= 0 { SandboxAccess.release(previous) }
                } else {
                    lock.unlock()
                    if grant >= 0 { SandboxAccess.release(grant) }
                }
            }
        }
        queue.waitUntilAllOperationsAreFinished()

        guard let best, best.strength > 0 else {
            if bestGrant >= 0 { SandboxAccess.release(bestGrant) }
            return nil
        }
        return CandidateScore(
            path: best.path,
            grant: bestGrant,
            evidence: best.evidence,
            richness: best.richness,
            birth: best.birth,
            order: best.order
        )
    }

    private static func withResolvedContainers<T>(
        bundleIDs: [String],
        hints: [String: [String]] = [:],
        preferredFingerprints: [String: Data] = [:],
        operation: ([String: URL]) throws -> T
    ) throws -> T {
        var roots: [String: URL] = [:]
        var grants: [Int64] = []
        defer {
            for grant in grants { SandboxAccess.release(grant) }
        }

        for bundleID in bundleIDs {
            var chosenPath: String?
            var chosenGrant: Int64 = -1

            if let preferred = preferredFingerprints[bundleID] {
                // Restore/reset: the journal records the container fingerprint
                // used at apply time, so restore always targets exactly the
                // same container and never touches files in another copy.
                var pool = ContainerStore.rememberedApplicationContainerCandidates(bundleID: bundleID)
                if !pool.contains(where: { containerFingerprint($0) == preferred }) {
                    for candidate in ContainerStore.indexedApplicationContainerCandidates(bundleID: bundleID)
                    where !pool.contains(candidate) {
                        pool.append(candidate)
                    }
                }
                if !pool.contains(where: { containerFingerprint($0) == preferred }) {
                    for candidate in ContainerStore.allApplicationContainerPaths()
                    where !pool.contains(canonicalContainerPath(candidate)) {
                        pool.append(candidate)
                    }
                }
                if let matched = pool.first(where: { containerFingerprint($0) == preferred }) {
                    chosenPath = matched
                } else if let resolved = ContainerStore.resolveAppContainerPath(bundleID: bundleID, refresh: true),
                          containerFingerprint(resolved) == preferred {
                    chosenPath = resolved
                } else {
                    // PatchTransaction verifies the fingerprint before any
                    // write and fails safely instead of touching this fallback.
                    chosenPath = pool.first
                }
            } else {
                // Apply: pick the candidate that really holds the app's data.
                let evidence = evidenceSpec(
                    bundleID: bundleID,
                    hints: hints[bundleID] ?? []
                )
                let remembered = ContainerStore.rememberedApplicationContainerCandidates(bundleID: bundleID)
                let verifiedPath = ContainerStore.verifiedApplicationContainerPath(for: bundleID)
                var selected: CandidateScore?

                // Fast path: the remembered path is tried first, but it is only
                // accepted without further work when it is the verified
                // official container or carries the definitive preferences
                // plist proof. A duplicate that merely contains folders from an
                // earlier faulty inject is not trusted.
                if !remembered.isEmpty {
                    selected = selectContainer(from: remembered, evidence: evidence)
                    let isVerified = selected.map {
                        canonicalContainerPath($0.path) == verifiedPath
                    } ?? false
                    if (selected?.evidence ?? 0) < 2000, !isVerified {
                        if let keep = selected, keep.grant >= 0 {
                            SandboxAccess.release(keep.grant)
                        }
                        selected = nil
                    }
                }
                if selected == nil {
                    let indexed = ContainerStore.indexedApplicationContainerCandidates(bundleID: bundleID)
                    var pool: [String] = []
                    for candidate in remembered + indexed {
                        let canonical = canonicalContainerPath(candidate)
                        if !pool.contains(canonical) { pool.append(candidate) }
                    }
                    selected = selectContainer(from: pool, evidence: evidence)
                }
                let selectedIsVerified = selected.map {
                    canonicalContainerPath($0.path) == verifiedPath
                } ?? false
                if (selected?.evidence ?? 0) < 2000, !selectedIsVerified {
                    // The indexed candidates have no definitive proof of being
                    // the real installed container. This happens when an old
                    // faulty activation left the official container orphaned
                    // while a duplicate took over the bundle id. Scan every
                    // app-data container on disk and pick the one with the
                    // app's real data (preferences plist, nested target
                    // folders, richness, oldest birth date).
                    let fallbackPath = selected?.path
                    if let keep = selected, keep.grant >= 0 {
                        SandboxAccess.release(keep.grant)
                    }
                    selected = nil
                    if let found = scanAllContainersForEvidence(evidence: evidence) {
                        selected = found
                        ContainerStore.markResolvedAppContainerVerified(found.path, for: bundleID)
                    } else if let fallbackPath {
                        selected = CandidateScore(
                            path: fallbackPath,
                            grant: -1,
                            evidence: 0,
                            richness: 0,
                            birth: .distantFuture,
                            order: 0
                        )
                    }
                } else if let selected, selected.evidence >= 2000,
                          canonicalContainerPath(selected.path) != verifiedPath {
                    ContainerStore.markResolvedAppContainerVerified(selected.path, for: bundleID)
                }
                if let selected {
                    chosenPath = selected.path
                    chosenGrant = selected.grant
                    log("patch: container for \(bundleID) -> \(selected.path) evidence=\(selected.evidence) richness=\(selected.richness)")
                }
            }

            guard let path = chosenPath else {
                throw PatchPackageError.targetAppUnavailable(bundleID)
            }
            if chosenGrant < 0 {
                chosenGrant = ContainerStore.grantContainerAccess(
                    canonicalContainerPath(path),
                    writable: true
                )
            }
            if chosenGrant >= 0 { grants.append(chosenGrant) }
            ContainerStore.rememberResolvedAppContainerPath(path, for: bundleID)
            roots[bundleID] = PatchPathValidator.canonicalFileURL(
                URL(fileURLWithPath: path, isDirectory: true)
            )
        }
        return try operation(roots)
    }
}
