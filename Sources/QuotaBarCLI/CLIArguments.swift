import Foundation

struct CLIArguments: Equatable, Sendable {
    var providerID: String?
    var force = false
    var diagnostic = false
    var diagnoseTPS = false
    var warmCache = false
    var showHelp = false
    var showVersion = false

    static func parse(_ arguments: [String]) throws -> CLIArguments {
        var parsed = CLIArguments()
        for argument in arguments {
            switch argument {
            case "--force": parsed.force = true
            case "--diagnose": parsed.diagnostic = true
            case "--diagnose-tps": parsed.diagnoseTPS = true
            case "--warm-cache": parsed.warmCache = true
            case "-h", "--help": parsed.showHelp = true
            case "-v", "--version": parsed.showVersion = true
            default:
                if argument.hasPrefix("-") {
                    throw CLIError.usage("Unknown option: \(argument)")
                }
                guard parsed.providerID == nil else {
                    throw CLIError.usage("Only one provider can be requested at a time.")
                }
                parsed.providerID = argument.lowercased()
            }
        }
        if parsed.diagnoseTPS, parsed.force || parsed.diagnostic || parsed.providerID != nil {
            throw CLIError.usage("--diagnose-tps reads all supported local timing sources and takes no provider or refresh option.")
        }
        if parsed.warmCache && !parsed.diagnoseTPS {
            throw CLIError.usage("--warm-cache requires --diagnose-tps.")
        }
        return parsed
    }
}

enum CLIError: Error, Equatable {
    case usage(String)
    case appDefaultsUnavailable
}
