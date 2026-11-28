import Foundation

// Binary scan-cache layouts for the two largest caches. Each layout writes every stored field, so a
// decoded item equals the parsed one exactly. When a field is added to one of these items, add it
// here and change `binaryLayout` in the same commit.

extension ClaudeLogUsageScanner.Entry: JSONLScanCacheBinaryItem {
    static let binaryLayout: UInt32 = 0x434C_0001

    private enum Flag {
        static let messageID: UInt8 = 1 << 0
        static let requestID: UInt8 = 1 << 1
        static let isSidechain: UInt8 = 1 << 2
        static let hasSpeed: UInt8 = 1 << 3
        static let costUSD: UInt8 = 1 << 4
        static let model: UInt8 = 1 << 5
        static let all: UInt8 = (1 << 6) - 1
    }

    func write(to writer: inout JSONLScanCacheItemWriter) {
        var flags: UInt8 = 0
        if messageID != nil { flags |= Flag.messageID }
        if requestID != nil { flags |= Flag.requestID }
        if isSidechain { flags |= Flag.isSidechain }
        if hasSpeed { flags |= Flag.hasSpeed }
        if costUSD != nil { flags |= Flag.costUSD }
        if model != nil { flags |= Flag.model }
        writer.out.u8(flags)
        writer.out.date(timestamp)
        writer.out.tokens(tokens)
        if let messageID { writer.out.string(messageID) }
        if let requestID { writer.out.string(requestID) }
        if let costUSD { writer.out.f64(costUSD) }
        if let model { writer.shared(model) }
    }

    init?(from reader: inout JSONLScanCacheItemReader) {
        guard let flags = reader.input.u8(), flags & ~Flag.all == 0,
              let timestamp = reader.input.date(),
              let tokens = reader.input.tokens()
        else { return nil }
        self.init(timestamp: timestamp, tokens: tokens)
        isSidechain = flags & Flag.isSidechain != 0
        hasSpeed = flags & Flag.hasSpeed != 0
        if flags & Flag.messageID != 0 {
            guard let value = reader.input.string() else { return nil }
            messageID = value
        }
        if flags & Flag.requestID != 0 {
            guard let value = reader.input.string() else { return nil }
            requestID = value
        }
        if flags & Flag.costUSD != 0 {
            guard let value = reader.input.f64() else { return nil }
            costUSD = value
        }
        if flags & Flag.model != 0 {
            guard let value = reader.shared() else { return nil }
            model = value
        }
    }
}

extension CodexLogUsageScanner.Event: JSONLScanCacheBinaryItem {
    static let binaryLayout: UInt32 = 0x4344_0001

    private enum Flag {
        static let pricingModel: UInt8 = 1 << 0
        static let hasCompleteCostBreakdown: UInt8 = 1 << 1
        static let isFast: UInt8 = 1 << 2
        static let serviceTier: UInt8 = 1 << 3
        static let all: UInt8 = (1 << 4) - 1
    }

    func write(to writer: inout JSONLScanCacheItemWriter) {
        var flags: UInt8 = 0
        if pricingModel != nil { flags |= Flag.pricingModel }
        if hasCompleteCostBreakdown { flags |= Flag.hasCompleteCostBreakdown }
        if isFast { flags |= Flag.isFast }
        if serviceTier != nil { flags |= Flag.serviceTier }
        writer.out.u8(flags)
        writer.out.date(timestamp)
        writer.shared(model)
        writer.out.signedVarint(input)
        writer.out.signedVarint(cached)
        writer.out.signedVarint(output)
        writer.out.signedVarint(reasoning)
        writer.out.signedVarint(total)
        if let pricingModel { writer.shared(pricingModel) }
        if let serviceTier { writer.shared(serviceTier) }
    }

    init?(from reader: inout JSONLScanCacheItemReader) {
        guard let flags = reader.input.u8(), flags & ~Flag.all == 0,
              let timestamp = reader.input.date(),
              let model = reader.shared(),
              let input = reader.input.signedVarint(),
              let cached = reader.input.signedVarint(),
              let output = reader.input.signedVarint(),
              let reasoning = reader.input.signedVarint(),
              let total = reader.input.signedVarint()
        else { return nil }
        var pricingModel: String?
        if flags & Flag.pricingModel != 0 {
            guard let value = reader.shared() else { return nil }
            pricingModel = value
        }
        var serviceTier: String?
        if flags & Flag.serviceTier != 0 {
            guard let value = reader.shared() else { return nil }
            serviceTier = value
        }
        self.init(
            timestamp: timestamp,
            model: model,
            pricingModel: pricingModel,
            input: input,
            cached: cached,
            output: output,
            reasoning: reasoning,
            total: total,
            hasCompleteCostBreakdown: flags & Flag.hasCompleteCostBreakdown != 0,
            isFast: flags & Flag.isFast != 0,
            serviceTier: serviceTier
        )
    }
}

private extension LocalBinaryWriter {
    mutating func tokens(_ tokens: TokenBreakdown) {
        signedVarint(tokens.input)
        signedVarint(tokens.cacheWrite5m)
        signedVarint(tokens.cacheWrite1h)
        signedVarint(tokens.cacheRead)
        signedVarint(tokens.output)
        bool(tokens.isFast)
    }
}

private extension LocalBinaryReader {
    mutating func tokens() -> TokenBreakdown? {
        guard let input = signedVarint(),
              let cacheWrite5m = signedVarint(),
              let cacheWrite1h = signedVarint(),
              let cacheRead = signedVarint(),
              let output = signedVarint(),
              let isFast = bool()
        else { return nil }
        return TokenBreakdown(
            input: input,
            cacheWrite5m: cacheWrite5m,
            cacheWrite1h: cacheWrite1h,
            cacheRead: cacheRead,
            output: output,
            isFast: isFast
        )
    }
}
