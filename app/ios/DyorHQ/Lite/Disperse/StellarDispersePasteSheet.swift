// Paste list, and the review a pasted or imported list goes through before it joins the list
// (docs/DESIGN-stellar-native.md §3.5). Internal builds only (STELLAR_LITE).
#if STELLAR_LITE
import DyorKit
import DyorLite
import SwiftUI

/// Paste list: a box for many recipients at once, one per line (an address, then its amount if it has one), and
/// "Review N lines", which reads every line before anything joins the list (`StellarDisperseImportReview`). An imported
/// file opens here too, with its text in the box.
struct StellarDispersePasteSheet: View {
    /// The list the lines would join: an address it already holds is a duplicate.
    let list: DisperseList
    let code: String?
    /// Adds what the review kept; false when it no longer fits.
    let onAdd: (DisperseImport) -> Bool

    @Environment(\.dismiss) private var dismiss
    @State private var text: String
    @State private var reviewing: Reviewing?
    @FocusState private var editing: Bool

    init(list: DisperseList, code: String?, text: String, onAdd: @escaping (DisperseImport) -> Bool) {
        self.list = list
        self.code = code
        self.onAdd = onAdd
        _text = State(initialValue: text)
    }

    /// A text read, as the review opens on it.
    private struct Reviewing: Identifiable, Hashable {
        let id = UUID()
        let text: String
    }

    /// The lines that hold something: what Review reads.
    private var lineCount: Int {
        text.split(whereSeparator: \.isNewline).filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }.count
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: Space.group) {
                    VStack(alignment: .leading, spacing: Space.tight) {
                        Text("One line per recipient", tableName: "StellarDisperse", comment: "Paste list, in Disperse on Stellar: the heading over the box where a list of recipients is pasted")
                            .font(.headline)
                            .accessibilityAddTraits(.isHeader)
                        Text("An address, then its amount: a comma, a tab or a space between them. An address alone works too: enter or split its amount afterwards.", tableName: "StellarDisperse", comment: "Paste list, in Disperse on Stellar: how each pasted line is written")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    box
                    HStack(spacing: Space.tight) {
                        Button {
                            guard let pasted = UIPasteboard.general.string else { return }
                            Haptics.tap()
                            text = text.isEmpty ? pasted : text + (text.hasSuffix("\n") ? "" : "\n") + pasted
                        } label: {
                            Label("Paste", systemImage: "doc.on.clipboard")
                        }
                        .buttonStyle(.bordered)
                        .buttonBorderShape(.capsule)
                        if !text.isEmpty {
                            Button(role: .destructive) {
                                text = ""
                            } label: {
                                Text("Clear", tableName: "StellarDisperse", comment: "[tight] Disperse on Stellar, a button: empties the list of recipients (after asking), or the box a list is pasted in")
                            }
                            .buttonStyle(.bordered)
                            .buttonBorderShape(.capsule)
                        }
                    }
                }
                .padding(.horizontal, Space.gutter)
                .padding(.vertical, Space.base)
            }
            .scrollDismissesKeyboard(.interactively)
            .background(Color(.systemGroupedBackground))
            .navigationTitle(tr(LocalizedStringResource("Paste list", table: "StellarDisperse", comment: "[tight] The Disperse screen on Stellar, a button: opens a box to paste many recipients at once, one per line")))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
            }
            .safeAreaInset(edge: .bottom, spacing: 0) {
                PrimaryButton(title: Text("Review \(lineCount) lines", tableName: "StellarDisperse", comment: "Paste list, in Disperse on Stellar: the button that reads the pasted lines and shows what each one is. The value is how many lines hold something"),
                              isDisabled: lineCount == 0) {
                    editing = false
                    reviewing = Reviewing(text: text)
                }
                .padding(.horizontal, Space.gutter)
                .padding(.vertical, Space.close)
                .background(.bar)
            }
            .navigationDestination(item: $reviewing) { reviewing in
                StellarDisperseImportReview(reviewed: DisperseImport(text: reviewing.text, into: list), list: list, code: code) { reviewed in
                    if onAdd(reviewed) { dismiss() }
                } onCancel: {
                    dismiss()
                }
            }
        }
        .presentationDetents([.large])
        .presentationDragIndicator(.visible)
    }

    private var box: some View {
        TextEditor(text: $text)
            .font(.footnote.monospaced())
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            .focused($editing)
            .scrollContentBackground(.hidden)
            .frame(minHeight: 200)
            .padding(Space.tight)
            .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
            .overlay(alignment: .topLeading) {
                if text.isEmpty {
                    Text("address, amount", tableName: "StellarDisperse", comment: "Paste list, in Disperse on Stellar: the hint shown in the empty box, the shape of one line")
                        .font(.footnote.monospaced())
                        .foregroundStyle(.tertiary)
                        .padding(.horizontal, Space.close + 1)
                        .padding(.vertical, Space.base)
                        .allowsHitTesting(false)
                }
            }
            .accessibilityLabel(Text("One line per recipient", tableName: "StellarDisperse", comment: "Paste list, in Disperse on Stellar: the heading over the box where a list of recipients is pasted"))
    }
}

/// What a pasted or imported text holds, line by line, before any of it joins the list: each line a recipient to
/// import (green), one whose address is already there (amber: keep it as a row of its own, merge its amount into the
/// first, or skip it) or a line that can't be read (red, with why). Chips filter the lines by kind. The lines that
/// can't be read can be shared, to fix where they came from.
struct StellarDisperseImportReview: View {
    @State var reviewed: DisperseImport
    let list: DisperseList
    let code: String?
    let onAdd: (DisperseImport) -> Void
    let onCancel: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var filter = DisperseImport.Filter.all

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Space.base) {
                StellarFlow(spacing: Space.tight) {
                    ForEach(DisperseImport.Filter.allCases, id: \.self) { kind in chip(kind) }
                }
                if filter == .duplicates, reviewed.count(.duplicates) > 1 {
                    HStack(spacing: Space.tight) {
                        Button {
                            Haptics.selection()
                            reviewed.chooseAll(.merge)
                        } label: {
                            Text("Merge all", tableName: "StellarDisperse", comment: "[tight] The review of a pasted list, in Disperse on Stellar: adds every duplicate line's amount to the row its address already has")
                        }
                        Button {
                            Haptics.selection()
                            reviewed.chooseAll(.skip)
                        } label: {
                            Text("Skip all", tableName: "StellarDisperse", comment: "[tight] The review of a pasted list, in Disperse on Stellar: leaves every duplicate line out")
                        }
                    }
                    .buttonStyle(.bordered)
                    .buttonBorderShape(.capsule)
                    .controlSize(.small)
                }
                let shown = reviewed.lines(filter)
                if shown.isEmpty {
                    Text("No lines of this kind.", tableName: "StellarDisperse", comment: "The review of a pasted list, in Disperse on Stellar: the filter chosen (Valid, Duplicates, Invalid) matches no line")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .padding(.vertical, Space.group)
                        .frame(maxWidth: .infinity)
                } else {
                    LazyVStack(spacing: 0) {
                        ForEach(shown) { line in
                            row(line)
                            if line.id != shown.last?.id { Divider().padding(.leading, Space.base) }
                        }
                    }
                    .cardBackground()
                    .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
                }
            }
            .padding(.horizontal, Space.gutter)
            .padding(.vertical, Space.base)
            .animation(Motion.spring(reduceMotion: reduceMotion), value: filter)
        }
        .background(Color(.systemGroupedBackground))
        .navigationTitle(tr(LocalizedStringResource("Review lines", table: "StellarDisperse", comment: "[tight] Disperse on Stellar: the title of the screen that shows what each pasted or imported line is, before any is added")))
        .navigationBarTitleDisplayMode(.inline)
        .safeAreaInset(edge: .bottom, spacing: 0) { footer }
        .sensoryFeedback(.selection, trigger: filter)
    }

    // MARK: Chips

    private func name(_ kind: DisperseImport.Filter) -> Text {
        switch kind {
        case .all: Text("All", tableName: "StellarDisperse", comment: "[tight] The review of a pasted list, in Disperse on Stellar, a filter: every line")
        case .valid: Text("Valid", tableName: "StellarDisperse", comment: "[tight] The review of a pasted list, in Disperse on Stellar, a filter: the lines that are a recipient to import")
        case .duplicates: Text("Duplicates", tableName: "StellarDisperse", comment: "[tight] The review of a pasted list, in Disperse on Stellar, a filter: the lines whose address is already there")
        case .invalid: Text("Invalid", tableName: "StellarDisperse", comment: "[tight] The review of a pasted list, in Disperse on Stellar, a filter: the lines that can't be read")
        }
    }

    private func chip(_ kind: DisperseImport.Filter) -> some View {
        let selected = filter == kind
        return Button {
            filter = kind
        } label: {
            HStack(spacing: 6) {
                name(kind).font(.subheadline.weight(.medium))
                Text(verbatim: "\(reviewed.count(kind))")
                    .font(.footnote.weight(.semibold))
                    .monospacedDigit()
                    .foregroundStyle(selected ? AnyShapeStyle(.white.opacity(0.85)) : AnyShapeStyle(.secondary))
            }
            .padding(.horizontal, Space.close)
            .frame(minHeight: 44)
            .background(selected ? AnyShapeStyle(Color.brand) : AnyShapeStyle(Color(.secondarySystemGroupedBackground)), in: Capsule())
            .foregroundStyle(selected ? AnyShapeStyle(.white) : AnyShapeStyle(.primary))
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    // MARK: Lines

    @ViewBuilder private func row(_ line: DisperseLine) -> some View {
        VStack(alignment: .leading, spacing: Space.tight) {
            HStack(alignment: .firstTextBaseline, spacing: Space.tight) {
                dot(line)
                Text("Line \(line.number)", tableName: "StellarDisperse", comment: "[tight] The review of a pasted list, in Disperse on Stellar: a line, by its number in the pasted text")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                Spacer(minLength: Space.tight)
                if let amount = amount(line) {
                    Text(verbatim: amount).font(.subheadline.weight(.semibold)).monospacedDigit()
                }
            }
            switch line.status {
            case .valid(let address, let amount):
                addressText(address)
                if amount == nil { quiet(Text("No amount yet", tableName: "StellarDisperse", comment: "The review of a pasted list, in Disperse on Stellar: a line holds an address alone, and its amount is entered afterwards")) }
            case .duplicate(let address, _, let first):
                addressText(address)
                duplicateNote(first).font(.footnote).foregroundStyle(Color.attention)
                choices(line)
            case .invalid(let problem):
                Text(verbatim: line.text)
                    .font(.footnote.monospaced())
                    .foregroundStyle(.secondary)
                    .lineLimit(3)
                    .textSelection(.enabled)
                Text(verbatim: StellarDisperseText.describe(problem)).font(.footnote).foregroundStyle(Color.negative)
            }
        }
        .padding(.horizontal, Space.base)
        .padding(.vertical, Space.close)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// The line's kind as a mark that reads without its color: a check, a warning, a cross.
    private func dot(_ line: DisperseLine) -> some View {
        let (symbol, color, label): (String, Color, Text) = switch line.status {
        case .valid: ("checkmark.circle.fill", .positive, name(.valid))
        case .duplicate: ("exclamationmark.circle.fill", .attention, Text("Duplicate", tableName: "StellarDisperse", comment: "[tight] VoiceOver, the review of a pasted list, in Disperse on Stellar: this line's address is already there"))
        case .invalid: ("xmark.circle.fill", .negative, name(.invalid))
        }
        return Image(systemName: symbol).font(.footnote).foregroundStyle(color).accessibilityLabel(label)
    }

    private func amount(_ line: DisperseLine) -> String? {
        let units: Int64? = switch line.status {
        case .valid(_, let amount), .duplicate(_, let amount, _): amount
        case .invalid: nil
        }
        // Exact, never rounded: what the recipient would be paid.
        return units.map { StellarDisperseText.exact($0, code: code ?? "", decimals: list.decimals).trimmingCharacters(in: .whitespaces) }
    }

    private func addressText(_ address: String) -> some View {
        Text(verbatim: address.stellarGrouped)
            .font(.caption.monospaced())
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityLabel(Text(verbatim: address))
            .speechSpellsOutCharacters()
    }

    private func quiet(_ text: Text) -> some View {
        text.font(.footnote).foregroundStyle(.secondary)
    }

    private func duplicateNote(_ first: DisperseLine.First) -> Text {
        switch first {
        case .line(let number):
            Text("Same address as line \(number).", tableName: "StellarDisperse", comment: "The review of a pasted list, in Disperse on Stellar: this line's address is also on an earlier line. The value is that line's number")
        case .list:
            Text("This address is already in your list.", tableName: "StellarDisperse", comment: "The review of a pasted list, in Disperse on Stellar: this line's address is one the list already holds")
        }
    }

    /// Merge and Skip for a duplicate line: one is on, or neither, which keeps the line as a row of its own.
    private func choices(_ line: DisperseLine) -> some View {
        let choice = reviewed.choice(for: line)
        return VStack(alignment: .leading, spacing: Space.tight) {
            HStack(spacing: Space.tight) {
                toggle(Text("Merge", tableName: "StellarDisperse", comment: "[tight] Disperse on Stellar, a button beside an address listed more than once: makes it one row with the amounts added up"),
                       on: choice == .merge) { reviewed.choose(choice == .merge ? .keep : .merge, for: line) }
                toggle(Text("Skip", tableName: "StellarDisperse", comment: "[tight] The review of a pasted list, in Disperse on Stellar, a button on a duplicate line: leaves this line out"),
                       on: choice == .skip) { reviewed.choose(choice == .skip ? .keep : .skip, for: line) }
            }
            switch choice {
            case .keep: quiet(Text("Added as a row of its own. You can merge it later.", tableName: "StellarDisperse", comment: "The review of a pasted list, in Disperse on Stellar: what happens to a duplicate line when neither Merge nor Skip is chosen"))
            case .merge: quiet(Text("Its amount is added to the first.", tableName: "StellarDisperse", comment: "The review of a pasted list, in Disperse on Stellar: what Merge does to a duplicate line"))
            case .skip: quiet(Text("Left out.", tableName: "StellarDisperse", comment: "The review of a pasted list, in Disperse on Stellar: what Skip does to a duplicate line"))
            }
        }
    }

    private func toggle(_ title: Text, on: Bool, action: @escaping () -> Void) -> some View {
        Button {
            Haptics.selection()
            action()
        } label: {
            title.font(.subheadline.weight(.medium))
                .padding(.horizontal, Space.base)
                .frame(minHeight: 36)
                .background(on ? AnyShapeStyle(Color.brand) : AnyShapeStyle(Color(.tertiarySystemFill)), in: Capsule())
                .foregroundStyle(on ? AnyShapeStyle(.white) : AnyShapeStyle(.primary))
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(on ? .isSelected : [])
    }

    // MARK: Footer

    private var footer: some View {
        let over = reviewed.over(list)
        let invalid = reviewed.invalidText
        return VStack(spacing: Space.close) {
            Text("\(reviewed.recipientsToImport) recipients to import", tableName: "StellarDisperse", comment: "The review of a pasted list, in Disperse on Stellar: how many rows Add to list adds")
                .font(.subheadline.weight(.semibold))
                .monospacedDigit()
                .contentTransition(.numericText())
            if over > 0 {
                Text("That's \(over) more than the list has room for.", tableName: "StellarDisperse", comment: "The review of a pasted list, in Disperse on Stellar: the import holds more recipients than a dispersal takes. The value is how many too many")
                    .font(.footnote)
                    .foregroundStyle(Color.attention)
                    .multilineTextAlignment(.center)
            }
            if !invalid.isEmpty {
                // Shared, never put on the pasteboard: the pasteboard gets addresses only (FormattedTextIsolationTests), and
                // another app can read what's there. The share sheet's own Copy is the user's choice.
                ShareLink(item: invalid) {
                    Label {
                        Text("Share invalid lines", tableName: "StellarDisperse", comment: "[tight] The review of a pasted list, in Disperse on Stellar, a button: shares the lines that can't be read, to fix them at their source")
                    } icon: {
                        Image(systemName: "square.and.arrow.up")
                    }
                }
                .font(.footnote)
                .buttonStyle(.bordered)
                .buttonBorderShape(.capsule)
                .controlSize(.small)
            }
            HStack(spacing: Space.close) {
                Button {
                    onCancel()
                } label: {
                    Text("Cancel").fontWeight(.semibold).frame(maxWidth: .infinity, minHeight: 50)
                }
                .buttonStyle(.plain)
                .background(Color(.secondarySystemGroupedBackground), in: Capsule())
                PrimaryButton(title: Text("Add to list", tableName: "StellarDisperse", comment: "[tight] The review of a pasted list, in Disperse on Stellar: the button that adds the recipients kept to the list"),
                              isDisabled: reviewed.recipientsToImport == 0 && !mergesAny || over > 0) {
                    onAdd(reviewed)
                }
            }
        }
        .padding(.horizontal, Space.gutter)
        .padding(.vertical, Space.close)
        .frame(maxWidth: .infinity)
        .background(.bar)
    }

    /// Whether a duplicate line merges into the list: an import that adds no row can still change amounts.
    private var mergesAny: Bool {
        reviewed.lines(.duplicates).contains { reviewed.choice(for: $0) == .merge }
    }
}
#endif
