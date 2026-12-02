import Foundation

/// The dim second line of a session's row in the left column.
public enum SessionRowText {
    /// `model · activity`: the model as a person reads it (`AgentCard.modelLabel`), then what the session
    /// is doing. Either half alone when the other is missing or blank; nil when both are.
    public static func detail(model: String?, activity: String?) -> String? {
        let named = model.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .flatMap { $0.isEmpty ? nil : AgentCard.modelLabel($0) }
        let doing = activity.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.flatMap { $0.isEmpty ? nil : $0 }
        let parts = [named, doing].compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }
}
