import Foundation

public enum UsageAggregatorError: LocalizedError, Equatable {
    case invalidBytes
    case overflow
    case pendingLimitExceeded

    public var errorDescription: String? {
        switch self {
        case .invalidBytes: return "usage bytes must be non-negative"
        case .overflow: return "usage aggregate overflowed Int64"
        case .pendingLimitExceeded: return "usage pending queue reached its limit"
        }
    }
}

public final class UsageAggregator: @unchecked Sendable {
    private struct Key: Hashable {
        let day: String
        let bucketStart: Date
        let appKey: String
        let programKey: String
    }

    private struct Pending {
        var daily: DailyUsageAggregate
        var bucket: UsageBucketAggregate
    }

    private struct RouteKey: Hashable {
        let day: String
        let appKey: String
        let programKey: String
        let route: TrafficRoute
    }

    private struct DomainKey: Hashable {
        let day: String
        let appKey: String
        let domain: String
        let host: String
        let route: TrafficRoute
    }

    private let lock = NSLock()
    private let store: UsageStore
    private let calendar: Calendar
    private let maxPendingEntries: Int
    private var pending: [Key: Pending] = [:]
    private var pendingRoutes: [RouteKey: RouteUsageAggregate] = [:]
    private var pendingDomains: [DomainKey: DomainUsageAggregate] = [:]

    public init(
        store: UsageStore,
        calendar: Calendar = .autoupdatingCurrent,
        maxPendingEntries: Int = 10_000
    ) {
        self.store = store
        self.calendar = calendar
        self.maxPendingEntries = max(1, maxPendingEntries)
    }

    public var pendingEntryCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return pending.count
    }

    /// Discards samples that have not reached SQLite yet. Used only for an
    /// explicit user request to clear all statistics.
    public func discardPending() {
        lock.lock()
        pending.removeAll(keepingCapacity: true)
        pendingRoutes.removeAll(keepingCapacity: true)
        pendingDomains.removeAll(keepingCapacity: true)
        lock.unlock()
    }

    public func ingest(_ delta: UsageDelta) throws {
        guard delta.downloadBytes >= 0, delta.uploadBytes >= 0 else {
            throw UsageAggregatorError.invalidBytes
        }
        guard delta.downloadBytes > 0 || delta.uploadBytes > 0 else { return }

        let day = dayKey(for: delta.sampledAt)
        let bucketStart = bucketStart(for: delta.sampledAt)
        let key = Key(day: day, bucketStart: bucketStart, appKey: delta.appKey, programKey: delta.programKey)

        lock.lock()
        defer { lock.unlock() }

        if let route = delta.route {
            let routeKey = RouteKey(day: day, appKey: delta.appKey, programKey: delta.programKey, route: route)
            if pendingRoutes[routeKey] == nil, pendingRoutes.count >= maxPendingEntries {
                throw UsageAggregatorError.pendingLimitExceeded
            }
            if pending[key] == nil, pending.count >= maxPendingEntries {
                throw UsageAggregatorError.pendingLimitExceeded
            }
            pendingRoutes[routeKey] = try merge(pendingRoutes[routeKey], with: delta, key: routeKey)
        }

        if var existing = pending[key] {
            existing.daily = try merge(existing.daily, with: delta)
            existing.bucket = try merge(existing.bucket, with: delta)
            pending[key] = existing
            recordDomain(delta, day: day)
            return
        }

        guard pending.count < maxPendingEntries else {
            throw UsageAggregatorError.pendingLimitExceeded
        }

        pending[key] = Pending(
            daily: DailyUsageAggregate(
                day: day,
                appKey: delta.appKey,
                displayName: delta.displayName,
                category: delta.category,
                bundleID: delta.bundleID,
                bundlePath: delta.bundlePath,
                executablePath: delta.executablePath,
                firstSeenAt: delta.sampledAt,
                lastSeenAt: delta.sampledAt,
                downloadBytes: delta.downloadBytes,
                uploadBytes: delta.uploadBytes,
                sampleCount: 1,
                program: delta.program
            ),
            bucket: UsageBucketAggregate(
                bucketStart: bucketStart,
                appKey: delta.appKey,
                displayName: delta.displayName,
                category: delta.category,
                bundleID: delta.bundleID,
                bundlePath: delta.bundlePath,
                executablePath: delta.executablePath,
                firstSeenAt: delta.sampledAt,
                lastSeenAt: delta.sampledAt,
                downloadBytes: delta.downloadBytes,
                uploadBytes: delta.uploadBytes,
                sampleCount: 1,
                program: delta.program
            )
        )
        recordDomain(delta, day: day)
    }

    @discardableResult
    public func flush() throws -> Int {
        lock.lock()
        defer { lock.unlock() }

        let values = Array(pending.values)
        guard !values.isEmpty else { return 0 }

        try store.apply(
            values.map(\.daily),
            bucketAggregates: values.map(\.bucket),
            routeAggregates: Array(pendingRoutes.values),
            domainAggregates: Array(pendingDomains.values)
        )
        pending.removeAll(keepingCapacity: true)
        pendingRoutes.removeAll(keepingCapacity: true)
        pendingDomains.removeAll(keepingCapacity: true)
        return values.count
    }

    private func recordDomain(_ delta: UsageDelta, day: String) {
        guard delta.category != .proxyTransport, let route = delta.route, route.isProxied,
              let domain = delta.domain, !domain.isEmpty else { return }
        let host = delta.host ?? ""
        let key = DomainKey(day: day, appKey: delta.appKey, domain: domain, host: host, route: route)
        let existing = pendingDomains[key]
        guard existing != nil || pendingDomains.count < maxPendingEntries else { return }
        pendingDomains[key] = DomainUsageAggregate(
            day: day, appKey: delta.appKey, domain: domain, host: host, route: route,
            lastSeenAt: max(existing?.lastSeenAt ?? delta.sampledAt, delta.sampledAt),
            downloadBytes: saturatingAdd(existing?.downloadBytes ?? 0, delta.downloadBytes),
            uploadBytes: saturatingAdd(existing?.uploadBytes ?? 0, delta.uploadBytes)
        )
    }

    private func saturatingAdd(_ lhs: Int64, _ rhs: Int64) -> Int64 {
        let (sum, overflow) = lhs.addingReportingOverflow(rhs)
        return overflow ? Int64.max : sum
    }

    private func merge(
        _ aggregate: RouteUsageAggregate?,
        with delta: UsageDelta,
        key: RouteKey
    ) throws -> RouteUsageAggregate {
        guard let aggregate else {
            return RouteUsageAggregate(
                day: key.day,
                appKey: key.appKey,
                programKey: key.programKey,
                route: key.route,
                lastSeenAt: delta.sampledAt,
                downloadBytes: delta.downloadBytes,
                uploadBytes: delta.uploadBytes
            )
        }
        let downloadResult = aggregate.downloadBytes.addingReportingOverflow(delta.downloadBytes)
        let uploadResult = aggregate.uploadBytes.addingReportingOverflow(delta.uploadBytes)
        guard !downloadResult.overflow, !uploadResult.overflow else {
            throw UsageAggregatorError.overflow
        }
        return RouteUsageAggregate(
            day: aggregate.day,
            appKey: aggregate.appKey,
            programKey: aggregate.programKey,
            route: aggregate.route,
            lastSeenAt: max(aggregate.lastSeenAt, delta.sampledAt),
            downloadBytes: downloadResult.partialValue,
            uploadBytes: uploadResult.partialValue
        )
    }

    private func merge(
        _ aggregate: DailyUsageAggregate,
        with delta: UsageDelta
    ) throws -> DailyUsageAggregate {
        let downloadResult = aggregate.downloadBytes.addingReportingOverflow(delta.downloadBytes)
        let uploadResult = aggregate.uploadBytes.addingReportingOverflow(delta.uploadBytes)
        let sampleResult = aggregate.sampleCount.addingReportingOverflow(1)
        guard !downloadResult.overflow, !uploadResult.overflow, !sampleResult.overflow else {
            throw UsageAggregatorError.overflow
        }

        return DailyUsageAggregate(
            day: aggregate.day,
            appKey: aggregate.appKey,
            displayName: delta.displayName,
            category: delta.category,
            bundleID: delta.bundleID,
            bundlePath: delta.bundlePath,
            executablePath: delta.executablePath,
            firstSeenAt: min(aggregate.firstSeenAt, delta.sampledAt),
            lastSeenAt: max(aggregate.lastSeenAt, delta.sampledAt),
            downloadBytes: downloadResult.partialValue,
            uploadBytes: uploadResult.partialValue,
            sampleCount: sampleResult.partialValue,
            program: delta.program ?? aggregate.program
        )
    }

    private func merge(
        _ aggregate: UsageBucketAggregate,
        with delta: UsageDelta
    ) throws -> UsageBucketAggregate {
        let downloadResult = aggregate.downloadBytes.addingReportingOverflow(delta.downloadBytes)
        let uploadResult = aggregate.uploadBytes.addingReportingOverflow(delta.uploadBytes)
        let sampleResult = aggregate.sampleCount.addingReportingOverflow(1)
        guard !downloadResult.overflow, !uploadResult.overflow, !sampleResult.overflow else {
            throw UsageAggregatorError.overflow
        }

        return UsageBucketAggregate(
            bucketStart: aggregate.bucketStart,
            appKey: aggregate.appKey,
            displayName: delta.displayName,
            category: delta.category,
            bundleID: delta.bundleID,
            bundlePath: delta.bundlePath,
            executablePath: delta.executablePath,
            firstSeenAt: min(aggregate.firstSeenAt, delta.sampledAt),
            lastSeenAt: max(aggregate.lastSeenAt, delta.sampledAt),
            downloadBytes: downloadResult.partialValue,
            uploadBytes: uploadResult.partialValue,
            sampleCount: sampleResult.partialValue,
            program: delta.program ?? aggregate.program
        )
    }

    private func dayKey(for date: Date) -> String {
        let components = calendar.dateComponents([.year, .month, .day], from: date)
        return String(
            format: "%04d-%02d-%02d",
            components.year ?? 0,
            components.month ?? 0,
            components.day ?? 0
        )
    }

    private func bucketStart(for date: Date) -> Date {
        calendar.dateInterval(of: .minute, for: date)?.start ?? date
    }
}
