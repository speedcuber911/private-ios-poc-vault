import SwiftUI

/// One parked approval, with the two answers to it.
///
/// Shared deliberately. This card is shown in the Sessions tab and, since the run
/// stalls in front of whoever started it, inline in the chat transcript. A second
/// copy would drift, and the two surfaces disagreeing about what a command was
/// asking for is exactly the kind of thing nobody notices until it matters.
///
/// A card: it is the one thing in the transcript waiting on you, so it is
/// raised off the page with its label in the attention colour. Approve is the
/// filled action and Deny the quiet one, at equal width.
///
/// A question (Claude's AskUserQuestion) parks the same way but is answered,
/// not approved: its options are drawn in place and the picks go back with
/// the decision.
struct RelayApprovalCard: View {
    let approval: CodexApproval
    /// Absent in the chat transcript: the run is already open in front of you,
    /// so an "Open" button there would lead where you already are.
    var onOpen: (() -> Void)? = nil
    /// `answers` is keyed by question text, and set only when a question was answered.
    let onDecision: (CodexApprovalDecision, _ answers: [String: String]?) -> Void

    @Environment(\.relayTheme) private var theme

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .center, spacing: RelaySpace.sm) {
                Image(systemName: approval.isQuestion ? "questionmark.bubble" : "hand.raised")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(theme.statusWarning)
                Text(approval.isQuestion ? "Needs your answer" : "Needs approval")
                    .font(RelayTheme.sectionFont)
                    .foregroundStyle(theme.statusWarning)
                Spacer(minLength: RelaySpace.sm)
                if let onOpen {
                    Button(action: onOpen) {
                        HStack(spacing: 4) {
                            Text("Open")
                            Image(systemName: "chevron.right")
                                .font(.system(size: 13, weight: .semibold))
                        }
                        .font(RelayTheme.uiFont(14.5, weight: .medium))
                        .foregroundStyle(theme.foregroundMuted)
                        .frame(minHeight: RelayHitTarget.minimum)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .padding(.vertical, -14)
                    .accessibilityLabel("Open \(approval.provider.relayPresentation.title)")
                }
            }
            Text(approval.title)
                .font(RelayTheme.uiFont(18, weight: .semibold))
                .foregroundStyle(theme.foreground)
                .lineSpacing(3)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, RelaySpace.sm)
            if let questions = approval.questions, !questions.isEmpty {
                RelayQuestionForm(questions: questions, onDecision: onDecision)
                    // A new question for the same run must not inherit old picks.
                    .id(approval.id)
            } else {
                requestDetail
                HStack(spacing: RelaySpace.md) {
                    Button("Deny") { onDecision(.decline, nil) }
                        .buttonStyle(RelayApprovalButtonStyle(isPrimary: false))
                    Button("Approve") { onDecision(.accept, nil) }
                        .buttonStyle(RelayApprovalButtonStyle(isPrimary: true))
                }
                .padding(.top, RelaySpace.lg)
            }
        }
        .padding(RelaySpace.lg + 2)
        .background(theme.surface1, in: RoundedRectangle(cornerRadius: RelayRadius.lg + 2, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: RelayRadius.lg + 2, style: .continuous)
                .strokeBorder(theme.statusWarning.opacity(0.35), lineWidth: 1)
        }
        .shadow(color: Color.black.opacity(theme.isDark ? 0.22 : 0.06), radius: 12, y: 4)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(
            "\(approval.provider.relayPresentation.title) \(approval.isQuestion ? "question" : "approval request")"
        )
    }

    @ViewBuilder
    private var requestDetail: some View {
        if let command = approval.command?.trimmedNonEmpty {
            // Wraps anywhere inside its block; never a sideways scroll.
            Text(command)
                .font(RelayTheme.monoFont(13))
                .foregroundStyle(theme.foreground)
                .lineSpacing(3)
                .lineLimit(6)
                .truncationMode(.tail)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.vertical, RelaySpace.md)
                .padding(.horizontal, RelaySpace.md)
                .background(
                    theme.surface0,
                    in: RoundedRectangle(cornerRadius: RelayRadius.md, style: .continuous)
                )
                .overlay {
                    RoundedRectangle(cornerRadius: RelayRadius.md, style: .continuous)
                        .strokeBorder(theme.border.opacity(0.75), lineWidth: 0.6)
                }
                .padding(.top, RelaySpace.md)
        }
        if let reason = approval.reason?.trimmedNonEmpty {
            Text(reason)
                .font(RelayTheme.subheadlineFont)
                .foregroundStyle(theme.foregroundMuted)
                .lineSpacing(2)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, RelaySpace.sm)
        }
    }
}

/// The questions an agent asked, answered where they were asked: tap an option
/// (or several, where the agent allows it), or write your own. Send stays quiet
/// until every question has an answer; Skip tells the agent you passed.
///
/// Your own words are typed in an alert rather than a field in the transcript,
/// whose outside-tap keyboard dismissal would close the keyboard on every tap.
private struct RelayQuestionForm: View {
    let questions: [CodexApprovalQuestion]
    let onDecision: (CodexApprovalDecision, _ answers: [String: String]?) -> Void

    @Environment(\.relayTheme) private var theme
    @State private var picked: [String: Set<String>] = [:]
    @State private var written: [String: String] = [:]
    @State private var writing: CodexApprovalQuestion?
    @State private var draft = ""

    private var isComplete: Bool { questions.allSatisfy { answer(for: $0) != nil } }

    private var answers: [String: String] {
        Dictionary(
            questions.compactMap { question in answer(for: question).map { (question.question, $0) } },
            uniquingKeysWith: { first, _ in first }
        )
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(questions) { question in
                questionBlock(question)
                    .padding(.top, 16)
            }
            HStack(spacing: 12) {
                Button("Skip") { onDecision(.decline, nil) }
                    .buttonStyle(RelayApprovalButtonStyle(isPrimary: false))
                Button(questions.count == 1 ? "Send answer" : "Send answers") {
                    onDecision(.accept, answers)
                }
                .buttonStyle(RelayApprovalButtonStyle(isPrimary: isComplete))
                .disabled(!isComplete)
            }
            .padding(.top, 18)
        }
        .alert(
            "Your answer",
            isPresented: Binding(get: { writing != nil }, set: { if !$0 { writing = nil } }),
            presenting: writing
        ) { question in
            TextField(question.placeholder ?? "Type your answer", text: $draft)
                .keyboardType(question.kind == "number" ? .decimalPad : .default)
            Button("Use") { commitDraft(for: question) }
            Button("Cancel", role: .cancel) {}
        } message: { question in
            Text(question.question)
        }
    }

    private func questionBlock(_ question: CodexApprovalQuestion) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            if let header = question.header?.trimmedNonEmpty {
                RelayCapsLabel(text: header, color: theme.foregroundExtraMuted, size: 10)
                    .padding(.bottom, 4)
            }
            Text(question.question)
                .font(RelayTheme.uiFont(16, weight: .medium))
                .foregroundStyle(theme.foreground)
                .lineSpacing(3)
                .fixedSize(horizontal: false, vertical: true)
            if question.allowsMultiple {
                Text("Choose any")
                    .font(RelayTranscriptStyle.small)
                    .foregroundStyle(theme.foregroundMuted)
                    .padding(.top, 2)
            }
            VStack(spacing: 8) {
                if !question.isOpenEnded {
                    ForEach(question.options, id: \.label) { option in
                        optionRow(option, in: question)
                    }
                }
                ownAnswerRow(question)
            }
            .padding(.top, 10)
        }
    }

    private func optionRow(_ option: CodexApprovalQuestion.Option, in question: CodexApprovalQuestion) -> some View {
        let selected = picked[question.id]?.contains(option.label) == true
        return Button {
            toggle(option.label, in: question)
        } label: {
            RelayQuestionRow(selected: selected) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(option.label)
                        .font(RelayTheme.uiFont(16, weight: .medium))
                        .foregroundStyle(theme.foreground)
                        .fixedSize(horizontal: false, vertical: true)
                    if let detail = option.description?.trimmedNonEmpty {
                        Text(detail)
                            .font(RelayTheme.uiFont(13))
                            .foregroundStyle(theme.foregroundMuted)
                            .lineSpacing(2)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func ownAnswerRow(_ question: CodexApprovalQuestion) -> some View {
        let own = written[question.id]?.trimmedNonEmpty
        return Button {
            draft = written[question.id] ?? ""
            writing = question
        } label: {
            RelayQuestionRow(selected: own != nil, idleSymbol: "pencil") {
                Text(own ?? (question.isOpenEnded ? "Write your answer" : "Something else…"))
                    .font(RelayTheme.uiFont(16, weight: own == nil ? .regular : .medium))
                    .foregroundStyle(own == nil ? theme.foregroundMuted : theme.foreground)
                    .lineLimit(4)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(own != nil ? .isSelected : [])
    }

    /// One answer per question. A multi-select sends its picks in the agent's
    /// order with your own words last, comma-joined as the agent expects.
    private func answer(for question: CodexApprovalQuestion) -> String? {
        let own = written[question.id]?.trimmedNonEmpty
        let labels = question.options.map(\.label).filter { picked[question.id]?.contains($0) == true }
        guard question.allowsMultiple else { return own ?? labels.first }
        let all = labels + [own].compactMap { $0 }
        return all.isEmpty ? nil : all.joined(separator: ", ")
    }

    private func toggle(_ label: String, in question: CodexApprovalQuestion) {
        var selection = picked[question.id] ?? []
        if question.allowsMultiple {
            if selection.contains(label) { selection.remove(label) } else { selection.insert(label) }
        } else {
            // One choice: an option replaces whatever you wrote.
            selection = selection.contains(label) ? [] : [label]
            written[question.id] = nil
        }
        picked[question.id] = selection
    }

    private func commitDraft(for question: CodexApprovalQuestion) {
        let text = draft.trimmedNonEmpty
        written[question.id] = text
        if text != nil, !question.allowsMultiple { picked[question.id] = [] }
    }
}

/// An answer row: raised and ticked when picked.
private struct RelayQuestionRow<Content: View>: View {
    let selected: Bool
    var idleSymbol: String? = nil
    @ViewBuilder let content: Content

    @Environment(\.relayTheme) private var theme

    var body: some View {
        HStack(alignment: .center, spacing: RelaySpace.md) {
            content
                .multilineTextAlignment(.leading)
                .frame(maxWidth: .infinity, alignment: .leading)
            if selected {
                Image(systemName: "checkmark")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(theme.accent)
            } else if let idleSymbol {
                Image(systemName: idleSymbol)
                    .font(.system(size: 16, weight: .medium))
                    .foregroundStyle(theme.foregroundExtraMuted)
            }
        }
        .padding(.horizontal, RelaySpace.md + 2)
        .padding(.vertical, RelaySpace.md)
        .frame(minHeight: 50)
        .background(
            selected ? theme.surface3 : theme.surface2,
            in: RoundedRectangle(cornerRadius: RelayRadius.md, style: .continuous)
        )
        .overlay {
            if selected {
                RoundedRectangle(cornerRadius: RelayRadius.md, style: .continuous)
                    .strokeBorder(theme.accent.opacity(0.55), lineWidth: 1)
            }
        }
        .contentShape(RoundedRectangle(cornerRadius: RelayRadius.md, style: .continuous))
    }
}

/// The two answers: 46pt pills at equal width. Approve is the filled accent,
/// Deny the soft neutral. A disabled pill fades its label.
struct RelayApprovalButtonStyle: ButtonStyle {
    let isPrimary: Bool
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.relayTheme) private var theme

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(RelayTheme.uiFont(16, weight: .semibold))
            .foregroundStyle(isPrimary ? theme.accentForeground : isEnabled ? theme.foreground : theme.foregroundExtraMuted)
            .frame(maxWidth: .infinity)
            .frame(height: 48)
            .background(isPrimary ? theme.accent : theme.surface3, in: Capsule())
            .contentShape(Capsule())
            .opacity(configuration.isPressed ? 0.8 : (isPrimary && !isEnabled ? 0.45 : 1))
    }
}
