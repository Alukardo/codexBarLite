import Foundation

enum LocalCostPricing {
    private static let longContextInputThreshold = 272_000
    private static let longContextPremiumBaseModels = ["gpt-5.4", "gpt-5.5", "gpt-5.6", "gpt-6-astra", "gpt-6.1-sol"]
    private static let longContextPriorityModels: Set<String> = ["gpt-6-astra", "gpt-6.1-sol"]

    private static let defaultPricingByModel: [String: CodexBarModelPricing] = [
        "gpt-5": CodexBarModelPricing(inputUSDPerToken: 1.25e-6, cachedInputUSDPerToken: 1.25e-7, outputUSDPerToken: 1e-5),
        "gpt-5-codex": CodexBarModelPricing(inputUSDPerToken: 1.25e-6, cachedInputUSDPerToken: 1.25e-7, outputUSDPerToken: 1e-5),
        "gpt-5-pro": CodexBarModelPricing(inputUSDPerToken: 1.5e-5, cachedInputUSDPerToken: 1.5e-5, outputUSDPerToken: 1.2e-4),
        "gpt-5-mini": CodexBarModelPricing(inputUSDPerToken: 2.5e-7, cachedInputUSDPerToken: 2.5e-8, outputUSDPerToken: 2e-6),
        "gpt-5-nano": CodexBarModelPricing(inputUSDPerToken: 5e-8, cachedInputUSDPerToken: 5e-9, outputUSDPerToken: 4e-7),
        "gpt-5.1": CodexBarModelPricing(inputUSDPerToken: 1.25e-6, cachedInputUSDPerToken: 1.25e-7, outputUSDPerToken: 1e-5),
        "gpt-5.1-codex": CodexBarModelPricing(inputUSDPerToken: 1.25e-6, cachedInputUSDPerToken: 1.25e-7, outputUSDPerToken: 1e-5),
        "gpt-5.1-codex-max": CodexBarModelPricing(inputUSDPerToken: 1.25e-6, cachedInputUSDPerToken: 1.25e-7, outputUSDPerToken: 1e-5),
        "gpt-5.1-codex-mini": CodexBarModelPricing(inputUSDPerToken: 2.5e-7, cachedInputUSDPerToken: 2.5e-8, outputUSDPerToken: 2e-6),
        "gpt-5.2": CodexBarModelPricing(inputUSDPerToken: 1.75e-6, cachedInputUSDPerToken: 1.75e-7, outputUSDPerToken: 1.4e-5),
        "gpt-5.2-codex": CodexBarModelPricing(inputUSDPerToken: 1.75e-6, cachedInputUSDPerToken: 1.75e-7, outputUSDPerToken: 1.4e-5),
        "gpt-5.2-pro": CodexBarModelPricing(inputUSDPerToken: 2.1e-5, cachedInputUSDPerToken: 2.1e-5, outputUSDPerToken: 1.68e-4),
        "gpt-5.3-codex": CodexBarModelPricing(inputUSDPerToken: 1.75e-6, cachedInputUSDPerToken: 1.75e-7, outputUSDPerToken: 1.4e-5),
        "gpt-5.3-codex-spark": .zero,
        "gpt-5.4": CodexBarModelPricing(inputUSDPerToken: 2.5e-6, cachedInputUSDPerToken: 2.5e-7, outputUSDPerToken: 1.5e-5),
        "gpt-5.4-mini": CodexBarModelPricing(inputUSDPerToken: 7.5e-7, cachedInputUSDPerToken: 7.5e-8, outputUSDPerToken: 4.5e-6),
        "gpt-5.4-nano": CodexBarModelPricing(inputUSDPerToken: 2e-7, cachedInputUSDPerToken: 2e-8, outputUSDPerToken: 1.25e-6),
        "gpt-5.4-pro": CodexBarModelPricing(inputUSDPerToken: 3e-5, cachedInputUSDPerToken: 3e-5, outputUSDPerToken: 1.8e-4),
        "gpt-5.5": CodexBarModelPricing(inputUSDPerToken: 5e-6, cachedInputUSDPerToken: 5e-7, outputUSDPerToken: 3e-5),
        "gpt-5.5-pro": CodexBarModelPricing(inputUSDPerToken: 3e-5, cachedInputUSDPerToken: 3e-5, outputUSDPerToken: 1.8e-4),
        "gpt-5.6": CodexBarModelPricing(inputUSDPerToken: 5e-6, cachedInputUSDPerToken: 5e-7, outputUSDPerToken: 3e-5),
        "gpt-5.6-sol": CodexBarModelPricing(inputUSDPerToken: 5e-6, cachedInputUSDPerToken: 5e-7, outputUSDPerToken: 3e-5),
        "gpt-5.6-terra": CodexBarModelPricing(inputUSDPerToken: 2.5e-6, cachedInputUSDPerToken: 2.5e-7, outputUSDPerToken: 1.5e-5),
        "gpt-5.6-luna": CodexBarModelPricing(inputUSDPerToken: 1e-6, cachedInputUSDPerToken: 1e-7, outputUSDPerToken: 6e-6),
        // https://developers.openai.com/api/docs/models/gpt-6-astra (2026-09-09)
        "gpt-6-astra": CodexBarModelPricing(
            inputUSDPerToken: 1e-5, cachedInputUSDPerToken: 1e-6, outputUSDPerToken: 5e-5
        ),
        // https://developers.openai.com/api/docs/models/gpt-6-sol (2026-10-02)
        "gpt-6-sol": CodexBarModelPricing(
            inputUSDPerToken: 2e-6, cachedInputUSDPerToken: 2e-7, outputUSDPerToken: 1e-5
        ),
        // https://developers.openai.com/api/docs/models/gpt-6.1-sol (2026-10-01)
        "gpt-6.1-sol": CodexBarModelPricing(
            inputUSDPerToken: 2e-6, cachedInputUSDPerToken: 1e-7, outputUSDPerToken: 1e-5
        ),
        "qwen35_4b": .zero,
    ]

    private static let priorityPricingByModel: [String: CodexBarModelPricing] = [
        "gpt-5.4": CodexBarModelPricing(inputUSDPerToken: 5e-6, cachedInputUSDPerToken: 5e-7, outputUSDPerToken: 3e-5),
        "gpt-5.4-mini": CodexBarModelPricing(inputUSDPerToken: 1.5e-6, cachedInputUSDPerToken: 1.5e-7, outputUSDPerToken: 9e-6),
        "gpt-5.5": CodexBarModelPricing(inputUSDPerToken: 1.25e-5, cachedInputUSDPerToken: 1.25e-6, outputUSDPerToken: 7.5e-5),
        "gpt-5.6": CodexBarModelPricing(inputUSDPerToken: 1e-5, cachedInputUSDPerToken: 1e-6, outputUSDPerToken: 6e-5),
        "gpt-5.6-sol": CodexBarModelPricing(inputUSDPerToken: 1e-5, cachedInputUSDPerToken: 1e-6, outputUSDPerToken: 6e-5),
        "gpt-5.6-terra": CodexBarModelPricing(inputUSDPerToken: 5e-6, cachedInputUSDPerToken: 5e-7, outputUSDPerToken: 3e-5),
        "gpt-5.6-luna": CodexBarModelPricing(inputUSDPerToken: 2e-6, cachedInputUSDPerToken: 2e-7, outputUSDPerToken: 1.2e-5),
        "gpt-6-astra": CodexBarModelPricing(
            inputUSDPerToken: 2e-5, cachedInputUSDPerToken: 2e-6, outputUSDPerToken: 1e-4
        ),
        "gpt-6.1-sol": CodexBarModelPricing(
            inputUSDPerToken: 4e-6, cachedInputUSDPerToken: 2e-7, outputUSDPerToken: 2e-5
        ),
    ]

    static func defaultPricing(for model: String) -> CodexBarModelPricing? {
        let normalizedModel = self.normalizedModelID(model)
        if let pricing = self.defaultPricingByModel[normalizedModel] {
            return pricing
        }

        return nil
    }

    static func effectivePricing(
        for model: String,
        customPricingByModel: [String: CodexBarModelPricing] = [:]
    ) -> CodexBarModelPricing {
        let normalizedModel = self.normalizedModelID(model)
        return customPricingByModel[normalizedModel] ?? self.defaultPricing(for: normalizedModel) ?? .zero
    }

    private static func normalizedModelID(_ model: String) -> String {
        var trimmed = model.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("openai/") {
            trimmed = String(trimmed.dropFirst("openai/".count))
        }
        if trimmed == "gpt-5.6" {
            return "gpt-5.6-sol"
        }
        if trimmed == "gpt-6" {
            return "gpt-6-astra"
        }
        if let datedSuffix = trimmed.range(
            of: #"-\d{4}-\d{2}-\d{2}$"#,
            options: .regularExpression
        ) {
            let base = String(trimmed[..<datedSuffix.lowerBound])
            if base == "gpt-6" {
                return "gpt-6-astra"
            }
            if self.defaultPricingByModel[base] != nil {
                return base
            }
        }
        return trimmed
    }

    private static func modelID(_ model: String, isVariantOf baseModel: String) -> Bool {
        guard model.count > baseModel.count,
              model.hasPrefix(baseModel) else {
            return false
        }

        let delimiterIndex = model.index(model.startIndex, offsetBy: baseModel.count)
        switch model[delimiterIndex] {
        case "-", ".", "_", ":":
            return true
        default:
            return false
        }
    }
}
