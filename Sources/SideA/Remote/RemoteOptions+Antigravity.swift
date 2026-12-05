import Foundation
import SideACore
import SideAProtocol

extension RemoteOptions {
    struct AntigravityCatalog: Sendable {
        let config: ACPProcessLaunchConfig?
        let revisionKey: String
        let demo: Bool

        @MainActor init(_ store: AccountStore) {
            demo = store.isDemo
            if store.isInstalled(.antigravity), !demo, let instance = store.providers.instance("antigravity") {
                config = try? store.providers.launchConfig(instance)
                revisionKey = store.providers.runtimeKey(for: instance.id)
            } else {
                config = nil
                revisionKey = ""
            }
        }

        func models(cache: RemoteCache) async -> [ModelOption] {
            if demo {
                return AntigravityModelsParser.parse(
                    "gemini-4-neon-medium\tGemini 4 Neon (Medium)\ngemini-4-neon-high\tGemini 4 Neon (High)\ngemini-4-neon-xhigh\tGemini 4 Neon (Extra High)\ngemini-4-carbon-high\tGemini 4 Carbon (High)\nclaude-sonnet-5-5-medium\tClaude Sonnet 5.5 (Medium)\nclaude-sonnet-5-5-high\tClaude Sonnet 5.5 (High)"
                )
            }
            guard let config else { return [] }
            return (try? await cache.value("antigravity models \(revisionKey)", ttl: 600, staleTTL: 600) {
                let extra = config.arguments.first == "acp" ? Array(config.arguments.dropFirst()) : config.arguments
                let result = await HostedSessions.process(config.executable.path, ["models"] + extra,
                                                          environment: config.environment ?? [:], timeout: 15)
                guard result.status == 0 else { throw ProviderIssue("Antigravity couldn’t list its models.") }
                return AntigravityModelsParser.parse(result.output)
            }) ?? []
        }

        static func options(_ text: String) -> [ModelOption] { AntigravityModelsParser.parse(text) }
    }
}
