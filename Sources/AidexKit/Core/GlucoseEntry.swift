import Foundation

/// Reads a glucose value the user typed.
///
/// The decimal pad produces a comma in many locales ("5,5" mmol/L), which `Double(_:)`
/// rejects — a calibration entered that way would silently do nothing.
public enum GlucoseEntry {
    /// The value in whatever unit the user typed it, or `nil` if it is not one plain,
    /// non-negative number with at most one decimal separator (point or comma).
    public static func parse(_ text: String) -> Double? {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return nil }

        let separators = trimmed.filter { $0 == "." || $0 == "," }
        guard separators.count <= 1 else { return nil }

        guard let value = Double(trimmed.replacingOccurrences(of: ",", with: ".")),
              value.isFinite, value >= 0
        else { return nil }
        return value
    }
}
