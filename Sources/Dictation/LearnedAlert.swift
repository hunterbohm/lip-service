import Foundation
import Observation
import DictationCore
import UserNotifications

/// Ask for review without putting a suggested word or its aliases in Notification Center.
/// Older versions used the learned category for Undo, so keep handling those actions.
@MainActor final class LearnedAlert: NSObject, UNUserNotificationCenterDelegate {
    nonisolated private static let category = "learned"
    nonisolated private static let undo = "undo"
    nonisolated private static let suggestion = "dictionary-review"
    var onReview: () -> Void = {}
    private let center = UNUserNotificationCenter.current()
    var onUndo: (Vocabulary.Term) -> Void = { _ in }

    func start() {
        center.delegate = self
        center.setNotificationCategories([UNNotificationCategory(
            identifier: Self.category, actions: [UNNotificationAction(identifier: Self.undo, title: "Undo")],
            intentIdentifiers: [])])
        center.requestAuthorization(options: [.alert, .sound]) { _, _ in }
    }

    func suggest() {
        let content = UNMutableNotificationContent()
        content.title = "New dictionary suggestion"
        content.body = "Review the spelling in Dictionary before adding it."
        center.add(UNNotificationRequest(identifier: Self.suggestion, content: content, trigger: nil))
    }

    func withdraw() {
        center.removeDeliveredNotifications(withIdentifiers: [Self.suggestion])
        center.removePendingNotificationRequests(withIdentifiers: [Self.suggestion])
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification)
        async -> UNNotificationPresentationOptions { [.banner, .list] }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse) async {
        if response.notification.request.identifier == Self.suggestion {
            if response.actionIdentifier == UNNotificationDefaultActionIdentifier {
                await MainActor.run { onReview() }
            }
            return
        }
        let info = response.notification.request.content.userInfo
        guard response.actionIdentifier == Self.undo, let text = info["text"] as? String else { return }
        let term = Vocabulary.Term(text: text, aliases: info["aliases"] as? [String] ?? [])
        await MainActor.run { onUndo(term) }
    }
}

/// The single owner of the words waiting for a yes, shared by the menu bar, the Dictionary page and the coordinator.
/// Memory only: a word noticed in a fix is written to the dictionary only when the user adds it.
@MainActor @Observable final class FixSuggestionStore {
    static let shared = FixSuggestionStore()

    private(set) var suggestions = FixSuggestions()
    /// A word was added. The coordinator offers Undo on the bar.
    @ObservationIgnored var onAdded: (Vocabulary.Term) -> Void = { _ in }
    @ObservationIgnored var onEmpty: () -> Void = {}

    var waiting: [Vocabulary.Term] { suggestions.waiting }

    @discardableResult
    func propose(_ term: Vocabulary.Term, vocabulary: Vocabulary) -> Bool {
        suggestions.propose(term, vocabulary: vocabulary)
    }

    /// Adds the word from the file as it is now, so a hand edit made in the meantime is kept, and never over an entry
    /// the dictionary already has. The error message when the file could not be saved.
    @discardableResult
    func add(_ term: Vocabulary.Term, preferences: Preferences) -> String? {
        preferences.reloadVocabularyIfChanged()
        guard let accepted = suggestions.accept(term) else { return nil }
        let failure: String?
        do {
            if let vocabulary = try FixSuggestions.adding(accepted, to: preferences.current.vocabulary) {
                try preferences.saveVocabulary(vocabulary)
                onAdded(accepted)
            }
            failure = nil
        } catch let problem as TermProblem {
            failure = problem.message
        } catch {
            failure = error.localizedDescription
        }
        // A word that could not be saved stays in line, so the user can try again.
        if failure != nil { suggestions.propose(accepted, vocabulary: preferences.current.vocabulary) } else if waiting.isEmpty { onEmpty() }
        return failure
    }

    func ignore(_ text: String) {
        suggestions.ignore(text)
        if waiting.isEmpty { onEmpty() }
    }

    func clear() {
        suggestions = FixSuggestions()
        onEmpty()
    }

    /// Before showing the line, drops words the dictionary gained by hand.
    func refresh(preferences: Preferences) {
        preferences.reloadVocabularyIfChanged()
        let vocabulary = preferences.current.vocabulary
        if suggestions.waiting.contains(where: { term in vocabulary.terms.contains { $0.text.lowercased() == term.text.lowercased() } }) {
            suggestions.prune(against: vocabulary)
            if waiting.isEmpty { onEmpty() }
        }
    }
}
