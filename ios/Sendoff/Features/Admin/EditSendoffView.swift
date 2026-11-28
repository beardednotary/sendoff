import SwiftUI

/// Everything chosen in the create flow, on one page, until the Sendoff opens. The cover photo and
/// the Apple Music song have their own items in the detail menu.
struct EditSendoffView: View {
    @Environment(\.store) private var store
    @Environment(\.dismiss) private var dismiss
    @Environment(\.theme) private var theme
    @Environment(PurchaseManager.self) private var purchases
    var sendoff: Sendoff
    var onSaved: (Sendoff) -> Void

    @State private var draft: SendoffDraft
    @State private var tracks: [MusicTrack] = []
    @State private var saving = false
    @State private var error: String?

    init(sendoff: Sendoff, onSaved: @escaping (Sendoff) -> Void) {
        self.sendoff = sendoff
        self.onSaved = onSaved
        _draft = State(initialValue: SendoffDraft(sendoff))
    }

    private var first: String { draft.recipientName.isEmpty ? "they" : Sendoff.callName(draft.recipientName) }

    var body: some View {
        NavigationStack {
            ZStack {
                Paper()
                ScrollView {
                    VStack(alignment: .leading, spacing: 0) {
                        who
                        occasion
                        look
                        music
                        when
                        entries
                    }
                    .padding(.horizontal, 20)
                    .padding(.top, 8)
                    .padding(.bottom, 40)
                }
                .scrollDismissesKeyboard(.interactively)
            }
            .navigationTitle("Edit details")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button(saving ? "Saving…" : "Save") { Task { await save() } }
                        .fontWeight(.semibold)
                        .disabled(saving || !draft.isValid)
                }
            }
            .alert("Couldn't save", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
                Button("OK") {}
            } message: { Text(error ?? "") }
            .task { tracks = (try? await store.tracks()) ?? [] }
        }
        .tint(theme.inkColor)
    }

    // MARK: Sections

    private var who: some View {
        VStack(spacing: 14) {
            Field(label: "Their name", text: $draft.recipientName, placeholder: "Maria Reyes").textContentType(.name)
            Field(label: "From (optional)", text: $draft.fromLine, placeholder: "The whole fourth floor")
            Field(label: "A line for the cover (optional)", text: $draft.coverMessage, placeholder: "Thirty-one years. We tried to fit it in here.", axis: .vertical)
        }
        .padding(.top, 14)
    }

    private var occasion: some View {
        VStack(alignment: .leading, spacing: 0) {
            Eyebrow(text: "Occasion").padding(.top, 30)
            HStack {
                Text("The occasion").font(Typeface.body).foregroundStyle(theme.inkColor)
                Spacer()
                Picker("Occasion", selection: $draft.occasion) {
                    ForEach(Occasion.allCases) { Text($0.title).tag($0) }
                }
                .pickerStyle(.menu)
            }
            .padding(.vertical, 6)
        }
    }

    private var look: some View {
        VStack(alignment: .leading, spacing: 0) {
            Eyebrow(text: "Look").padding(.top, 30)
            ForEach(ThemeCatalog.all) { t in
                row(selected: draft.themeID == t.id) { draft.themeID = t.id } content: {
                    ZStack {
                        Circle().fill(t.paperColor)
                        Seal(initial: draft.recipientName.isEmpty ? "A" : Sendoff.initial(of: draft.recipientName), size: 30).environment(\.theme, t)
                    }
                    .frame(width: 44, height: 44)
                    .overlay(Circle().stroke(theme.ruleColor))
                    VStack(alignment: .leading, spacing: 2) {
                        Text(purchases.owns(t.id) || sendoff.plan >= .plus ? t.name : "\(t.name) · Plus").font(Typeface.bodyStrong).foregroundStyle(theme.inkColor)
                        Text(t.tagline).font(Typeface.caption).foregroundStyle(theme.faintInkColor)
                    }
                }
                if t.id != ThemeCatalog.all.last?.id { Rule() }
            }
            if !purchases.owns(draft.themeID), sendoff.plan < .plus {
                let look = ThemeCatalog.theme(draft.themeID), instead = ThemeCatalog.theme(draft.themeID.freeAlternative)
                Text("\(look.name) is free to try. Before it opens, add Sendoff Plus or get \(look.name) on its own, or \(first) will see \(instead.name).")
                    .font(Typeface.caption).foregroundStyle(theme.mutedInkColor)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.top, 12)
            }
        }
    }

    private var music: some View {
        VStack(alignment: .leading, spacing: 0) {
            Eyebrow(text: "Music when it opens").padding(.top, 30)
            if let song = sendoff.song {
                // The song is changed from the detail menu; this is what plays without Plus.
                Text("\(song.line) plays with Plus. Without it, \(first) hears the track below.")
                    .font(Typeface.caption).foregroundStyle(theme.mutedInkColor)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.top, 8).padding(.bottom, 4)
            }
            ForEach(tracks) { tr in
                row(selected: draft.musicTrackID == tr.id) { draft.musicTrackID = tr.id } content: {
                    Image(systemName: "music.note").foregroundStyle(theme.faintInkColor).frame(width: 44)
                    Text(tr.title).font(Typeface.bodyStrong).foregroundStyle(theme.inkColor)
                }
                Rule()
            }
            row(selected: draft.musicTrackID == nil) { draft.musicTrackID = nil } content: {
                Image(systemName: "speaker.slash").foregroundStyle(theme.faintInkColor).frame(width: 44)
                Text("No music").font(Typeface.bodyStrong).foregroundStyle(theme.inkColor)
            }
        }
    }

    private var when: some View {
        VStack(alignment: .leading, spacing: 0) {
            Eyebrow(text: "When").padding(.top, 30)
            Picker("Reveal", selection: $draft.reveal) {
                ForEach(RevealPolicy.allCases) { Text($0.title).tag($0) }
            }
            .pickerStyle(.segmented)
            .padding(.top, 12)

            VStack(spacing: 0) {
                if draft.reveal == .onDate {
                    // A date already past stays choosable, so opening the sheet doesn't move it.
                    DatePicker("Opens", selection: $draft.opensAt, in: min(draft.opensAt, .now)..., displayedComponents: [.date, .hourAndMinute])
                        .onChange(of: draft.opensAt) { _, new in
                            // As in the create flow: entries stop before it opens.
                            if draft.closesAt >= new { draft.closesAt = Calendar.current.date(byAdding: .hour, value: -12, to: new) ?? new }
                        }
                        .padding(.vertical, 10)
                    if sendoff.state == .collecting { Rule() }
                }
                if sendoff.state == .collecting {
                    DatePicker("Stop collecting", selection: $draft.closesAt, in: min(draft.closesAt, .now)..., displayedComponents: [.date, .hourAndMinute])
                        .padding(.vertical, 10)
                }
            }
            .font(Typeface.body).foregroundStyle(theme.inkColor)
            .padding(.top, 8)
        }
    }

    private var entries: some View {
        VStack(alignment: .leading, spacing: 0) {
            Eyebrow(text: "Entries").padding(.top, 30)
            ForEach(ModerationMode.allCases) { m in
                row(selected: draft.moderation == m) { draft.moderation = m } content: {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(m.title).font(Typeface.bodyStrong).foregroundStyle(theme.inkColor)
                        Text(m.detail).font(Typeface.caption).foregroundStyle(theme.faintInkColor)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                if m != ModerationMode.allCases.last { Rule() }
            }
            Stepper(value: $draft.goal, in: 5...500, step: 5) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Aim for \(draft.goal) people").font(Typeface.bodyStrong).foregroundStyle(theme.inkColor)
                    Text("A target for you, not a limit.").font(Typeface.caption).foregroundStyle(theme.faintInkColor)
                }
            }
            .padding(.top, 20)
        }
    }

    private func row<C: View>(selected: Bool, action: @escaping () -> Void, @ViewBuilder content: () -> C) -> some View {
        Button(action: action) {
            HStack(spacing: 14) {
                content()
                Spacer()
                if selected { Image(systemName: "checkmark").font(.system(size: 15, weight: .semibold)).foregroundStyle(theme.inkColor) }
            }
            .padding(.vertical, 12)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    // MARK: Save

    private func save() async {
        saving = true
        defer { saving = false }
        do {
            let saved = try await store.update(draft.applied(to: sendoff))
            onSaved(saved)
            dismiss()
        } catch {
            self.error = "Check your connection and try again. If it has opened in the meantime, it can't change any more."
        }
    }
}

extension SendoffDraft {
    /// The details of an existing Sendoff, to edit.
    init(_ s: Sendoff) {
        self.init()
        occasion = s.occasion
        recipientName = s.recipientName
        fromLine = s.fromLine ?? ""
        coverMessage = s.coverMessage ?? ""
        song = s.song
        themeID = s.themeID
        musicTrackID = s.musicTrackID
        reveal = s.reveal
        if let opens = s.opensAt { opensAt = opens }
        if let closes = s.closesAt { closesAt = closes }
        moderation = s.moderation
        goal = s.contributorGoal ?? goal
    }

    /// `s` with these details. Empty optional lines are saved as nothing, as at creation.
    func applied(to s: Sendoff) -> Sendoff {
        var out = s
        out.occasion = occasion
        out.recipientName = recipientName.trimmingCharacters(in: .whitespaces)
        let from = fromLine.trimmingCharacters(in: .whitespacesAndNewlines)
        out.fromLine = from.isEmpty ? nil : from
        let line = coverMessage.trimmingCharacters(in: .whitespacesAndNewlines)
        out.coverMessage = line.isEmpty ? nil : line
        out.themeID = themeID
        out.musicTrackID = musicTrackID
        out.reveal = reveal
        out.opensAt = reveal == .onDate ? opensAt : nil
        out.closesAt = closesAt
        out.moderation = moderation
        out.contributorGoal = goal
        return out
    }
}

#Preview {
    let store = MockStore()
    return EditSendoffView(sendoff: MockStore.sampleCollecting) { _ in }
        .appTheme()
        .environment(\.store, store)
        .environment(PurchaseManager(store: store))
}
