import ByteTraceCore
import Foundation

struct ByteTraceExportDocument: Encodable {
    struct Range: Encodable {
        let id: String
        let title: String
        let start: Date
        let end: Date
    }

    struct ApplicationUsage: Encodable {
        let day: String
        let appKey: String
        let displayName: String
        let category: String
        let bundleID: String?
        let bundlePath: String?
        let executablePath: String?
        let downloadBytes: Int64
        let uploadBytes: Int64
        let totalBytes: Int64
        let sampleCount: Int64
        /// 按路径（direct / proxied / proxy_node / proxy_rule_direct）汇总的字节数；
        /// 不含路径统计上线前的数据，代理传输为空。
        let routeBytes: [String: Int64]
    }

    /// 宿主下每个程序的流量；`programKey` 为空表示应用本身。
    struct ProgramUsage: Encodable {
        let appKey: String
        let programKey: String
        let displayName: String
        let executablePath: String?
        let downloadBytes: Int64
        let uploadBytes: Int64
        let totalBytes: Int64
        let routeBytes: [String: Int64]
    }

    /// 主域名下的一个主机名；`host` 为空串表示没有记录到主机名（schema 16 之前的历史记录，
    /// 或已关闭连接的残差无法确定主机名）。
    struct HostUsage: Encodable, Equatable {
        let host: String
        let downloadBytes: Int64
        let uploadBytes: Int64
        let totalBytes: Int64
    }

    struct DomainUsage: Encodable, Equatable {
        let appKey: String
        let domain: String
        let downloadBytes: Int64
        let uploadBytes: Int64
        let totalBytes: Int64
        let routeBytes: [String: Int64]
        /// 按流量从多到少排列。
        let hosts: [HostUsage]
    }

    let formatVersion: Int
    let accountingVersion: Int64
    let product: String
    let exportedAt: Date
    let range: Range
    let applicationUsage: [ApplicationUsage]
    let programUsage: [ProgramUsage]
    let domainUsage: [DomainUsage]
}
