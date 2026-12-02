import Foundation
import CoreFoundation

/// Provider-reported extra-usage money. No currency conversion is inferred.
struct ClaudeExtraUsage: Equatable {
    var enabled: Bool
    var usedAmount: Double
    var limitAmount: Double?
    var currency: String

    /// The official usage schema reports currency minor units. Unknown currency
    /// or missing spend is unavailable, not a zero-pound balance.
    static func parse(_ body: [String: Any]) -> ClaudeExtraUsage? {
        guard let extra = body["extra_usage"] as? [String: Any],
              let reported = extra["currency"] as? String else { return nil }
        let currency = reported.uppercased()
        guard Locale.Currency.isoCurrencies.contains(where: { $0.identifier == currency }), currency != "XXX", currency != "XTS" else { return nil }
        let formatter = currencyFormatter(currency)
        let divisor = pow(10, Double(formatter.maximumFractionDigits))
        func amount(_ key: String) -> Double? {
            guard let number = extra[key] as? NSNumber,
                  CFGetTypeID(number) != CFBooleanGetTypeID(),
                  number.doubleValue.isFinite, number.doubleValue >= 0 else { return nil }
            return number.doubleValue / divisor
        }
        guard let used = amount("used_credits") else { return nil }
        return ClaudeExtraUsage(enabled: extra["is_enabled"] as? Bool ?? false,
                                usedAmount: used, limitAmount: amount("monthly_limit"), currency: currency)
    }

    func formatted(_ amount: Double) -> String {
        Self.currencyFormatter(currency).string(from: NSNumber(value: amount)) ?? "\(currency) \(amount)"
    }

    func budgetFractionGBP(_ budget: Double) -> Double? {
        guard enabled, currency == "GBP", budget.isFinite, budget > 0 else { return nil }
        return usedAmount / budget
    }

    private static func currencyFormatter(_ currency: String) -> NumberFormatter {
        let formatter = NumberFormatter()
        formatter.locale = Locale(identifier: "en_GB")
        formatter.numberStyle = .currency
        formatter.currencyCode = currency
        return formatter
    }
}
