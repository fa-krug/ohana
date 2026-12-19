import Foundation

// What the server says went wrong, in the app's language: it sends a code with its numbers, and for
// older apps an English sentence, which is shown only for a code this app doesn't know (yet).

nonisolated extension LocalizedStringResource {
    /// The text in that language (the app's, unless told otherwise).
    func text(in locale: Locale) -> String {
        var resource = self
        resource.locale = locale
        return String(localized: resource)
    }
}

nonisolated extension KnowledgeStatusInfo.Backup {
    /// What to show of a problem; nil when there is none.
    func trouble(in locale: Locale = .current) -> String? {
        problem?.text(in: locale) ?? error
    }

    /// The backup went through, only not everything was there to be copied.
    var isIncomplete: Bool { problem?.code == "missing" }
}

nonisolated extension KnowledgeBackupProblem {
    private static let sentences: [String: LocalizedStringResource] = [
        "not_set_up": "The backup isn’t set up correctly. The server’s log says why.",
        "failed": "The server’s log says why.",
        "disk_full": "Your Ohana server has no space left.",
        "unreachable": "The backup storage can’t be reached.",
        "bad_answer": "The backup storage doesn’t answer as it should.",
        "media_empty": "The server’s folder for files and photos is empty. Is its disk connected?",
        "key_refused": "The backup storage refused the access key or its secret.",
        "no_bucket": "The bucket doesn’t exist."
    ]

    /// Nil for a code this app doesn't know.
    func text(in locale: Locale = .current) -> String? {
        switch code {
        case "refused":
            status.map { LocalizedStringResource("The backup storage refused it (\($0)).").text(in: locale) }
        case "unreadable":
            files.map { LocalizedStringResource("\($0) files couldn’t be backed up.").text(in: locale) }
        case "missing":
            missing(in: locale)
        case "wrong_region":
            region.map { LocalizedStringResource("The bucket is in another region (\($0)).").text(in: locale) }
                ?? LocalizedStringResource("The bucket is in another region.").text(in: locale)
        default:
            Self.sentences[code]?.text(in: locale)
        }
    }

    /// "1 document and 2 photos are missing on the server."
    private func missing(in locale: Locale) -> String? {
        let what: LocalizedStringResource
        switch (documents ?? 0, photos ?? 0) {
        case (0, 0): return nil
        case let (documents, 0): what = "\(documents) documents are missing on the server."
        case let (0, photos): what = "\(photos) photos are missing on the server."
        case let (documents, photos):
            let some = LocalizedStringResource("\(documents) documents").text(in: locale)
            let more = LocalizedStringResource("\(photos) photos").text(in: locale)
            what = "\(some) and \(more) are missing on the server."
        }
        guard unmounted == true else { return what.text(in: locale) }
        let why = LocalizedStringResource("The documents’ folder is empty. Is its disk connected?")
        return "\(what.text(in: locale)) \(why.text(in: locale))"
    }
}

nonisolated extension KnowledgeProblem {
    private static let sentences: [String: LocalizedStringResource] = [
        "failed": "Something went wrong on the server.",
        "timeout": "It took too long.",
        "interrupted": "The server was interrupted while at it.",
        "picture_gone": "The page’s picture is gone.",
        "document_gone": "The document is gone.",
        "text_too_long": "The document’s text would be too long.",
        "ai_timeout": "The AI took too long to answer.",
        "ai_unreachable": "The AI couldn’t be reached.",
        "ai_bad_answer": "The AI’s answer couldn’t be used.",
        "ai_empty_answer": "The AI’s answer was empty.",
        "ai_long_answer": "The AI’s answer was too long."
    ]

    /// Nil for a code this app doesn't know.
    func text(in locale: Locale = .current) -> String? {
        guard code == "ai_refused" else { return Self.sentences[code]?.text(in: locale) }
        // In the provider's own words.
        return detail.map { LocalizedStringResource("The AI provider answered: \($0)").text(in: locale) }
    }

    /// The reason to show: the problem's, else what the server wrote; nil for none.
    static func reason(_ problem: KnowledgeProblem?, _ error: String?, in locale: Locale = .current) -> String? {
        problem?.text(in: locale) ?? (error?.isEmpty == false ? error : nil)
    }
}

nonisolated extension FilesItem {
    /// "Deleted 3 days ago"; nil outside the trash and from a server that doesn't say when.
    func deletedText(now: Date = .now, in locale: Locale = .current) -> String? {
        guard let trashedAt else { return nil }
        // Never in the future, should the server's clock be ahead.
        let style = Date.AnchoredRelativeFormatStyle(anchor: min(trashedAt, now), presentation: .named, locale: locale)
        let text = LocalizedStringResource("Deleted \(now.formatted(style))").text(in: locale)
        // Some languages begin with when it was.
        return text.prefix(1).uppercased(with: locale) + text.dropFirst()
    }
}
