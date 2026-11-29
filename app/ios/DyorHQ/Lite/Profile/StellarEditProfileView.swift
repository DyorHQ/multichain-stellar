// Edit Profile on Stellar: the account's public photo and unique @handle (docs/API-lite.md: profile, handle). Internal
// builds only (STELLAR_LITE).
#if STELLAR_LITE
import DyorKit
import DyorLite
import PhotosUI
import StellarKit
import SwiftUI

/// Edit Profile on Stellar, pushed from the top of Profile: the account's public photo and its unique @handle, which
/// people see beside its launches and trades.
///
/// - The photo: Add or Change Photo picks one from the photo library; it is re-encoded on this iPhone (`avatarJPEG`, so
///   it carries no location or camera details), uploaded, checked by the server and saved (`ProfileStore.setAvatar`).
///   Remove Photo takes it away.
/// - The handle: the phone's own format rule says at once whether what is typed can be a handle; once the typing stops
///   (`StellarEditProfileModel.debounce`) the server says whether it is free, and why not in plain words. Save Profile
///   saves it; an empty field clears it, once the user confirms. It changes once a day once set, which the field says
///   before a change is saved; until it may change again the field is read-only and says when.
/// - A profile DyorHQ hid from everyone else says so here; its owner still sees it everywhere.
/// - Until DyorHQ's server has profiles (`ProfileStore.isAvailable` false after a 404), Save and the photo picker are
///   off, and the note at the top says why: profiles aren't on DyorHQ yet, so nothing can be saved. Every screen shows
///   the short Stellar address meanwhile.
/// - Where the account's Stellar session has no profiles at all (Stellar isn't set up for the account on this iPhone,
///   or it signed out of Stellar here), they are off too, and the note says that instead: set up or sign in to Stellar
///   on this iPhone first. It goes once the session has its store (`StellarEditProfileModel.unavailable`), and the
///   screen then reads that store's profile as it does on opening.
///
/// Nothing here is signed on chain, so there is no review: each change is saved as it is asked for.
struct StellarEditProfileView: View {
    @Environment(\.stellarSession) private var session
    @State private var model = StellarEditProfileModel()
    @State private var photoItem: PhotosPickerItem?

    private var profiles: ProfileStore? { session?.profiles }
    private var available: Bool { profiles?.isAvailable ?? false }
    private var own: StellarProfile? { profiles?.own }
    private var changeableAt: Date? { StellarEditProfileModel.changeableAt(own, now: Date()) }

    var body: some View {
        let identity = StellarIdentity(address: profiles?.owner, profiles: profiles)
        List {
            if let unavailable = StellarEditProfileModel.unavailable(profiles) {
                Section {
                    Label {
                        Paragraph(unavailable.note)
                    } icon: {
                        Image(systemName: "info.circle").foregroundStyle(.secondary)
                    }
                    .font(.subheadline)
                }
            }
            if StellarEditProfileModel.showsHiddenNote(own) {
                Section {
                    Label {
                        Paragraph(StellarEditProfileModel.hiddenNote)
                    } icon: {
                        Image(systemName: "eye.slash").foregroundStyle(Color.attention)
                    }
                    .font(.subheadline)
                }
            }
            photoSection(identity)
            handleSection
            Section {
                Button { Task { await model.save(profiles) } } label: {
                    HStack {
                        Text("Save Profile")
                        Spacer()
                        if model.saving { ProgressView().controlSize(.small) }
                    }
                }
                .disabled(!model.canSave(profiles, now: Date()))
            } footer: {
                VStack(alignment: .leading, spacing: 6) {
                    if let error = model.error {
                        InlineError(message: error)
                    } else if let notice = model.notice {
                        Label(notice, systemImage: "checkmark.circle.fill").foregroundStyle(Color.positive)
                    }
                    Paragraph(StellarEditProfileModel.publicNote)
                }
            }
        }
        .listStyle(.insetGrouped)
        // Save Profile with the field emptied: the handle goes, and none can be set again for a day, so it asks first.
        .confirmationDialog(Text(StellarEditProfileModel.clearTitle), isPresented: $model.confirmingClear, titleVisibility: .visible) {
            Button(role: .destructive) { Task { await model.save(profiles, clearConfirmed: true) } } label: {
                Text(StellarEditProfileModel.clearButton)
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(StellarEditProfileModel.clearMessage)
        }
        .navigationTitle(Text(StellarEditProfileModel.title))
        .navigationBarTitleDisplayMode(.inline)
        // The profile as the server has it now (its handle, when it may change, whether it is hidden), then the field
        // from it; again when the session's store appears while the screen is open (Stellar set up or signed in to
        // meanwhile), so the field and Save follow that store rather than none.
        .task(id: profiles.map(ObjectIdentifier.init)) {
            model.start(profiles)
            await profiles?.refresh()
            model.start(profiles, again: true)
        }
        .onChange(of: model.typed) { _, _ in model.typedChanged(profiles) }
        .onChange(of: photoItem) { _, item in
            guard let item else { return }
            Task {
                await model.setPhoto(item, profiles)
                photoItem = nil
            }
        }
        .onDisappear { model.stop() }
    }

    private func photoSection(_ identity: StellarIdentity) -> some View {
        Section {
            HStack(spacing: 16) {
                StellarAvatar(uri: identity.avatar, initials: identity.initials, size: 68)
                VStack(alignment: .leading, spacing: 6) {
                    PhotosPicker(selection: $photoItem, matching: .images) {
                        Label(identity.avatar == nil ? "Add Photo" : "Change Photo", systemImage: "camera")
                            .font(.subheadline.weight(.medium))
                    }
                    .disabled(!available || model.photoBusy)
                    if identity.avatar != nil {
                        Button(role: .destructive) { Task { await model.removePhoto(profiles) } } label: {
                            Label { Text(StellarEditProfileModel.removePhoto) } icon: { Image(systemName: "trash") }
                                .font(.subheadline.weight(.medium))
                        }
                        .disabled(!available || model.photoBusy)
                    }
                    if model.photoBusy {
                        HStack(spacing: 6) { ProgressView().controlSize(.small); Text("Uploading…").font(.caption).foregroundStyle(.secondary) }
                    } else {
                        Text("A square image works best.").font(.caption).foregroundStyle(.secondary)
                    }
                }
                Spacer(minLength: 0)
            }
            .padding(.vertical, 4)
            // Two controls in one row: each takes only its own taps.
            .buttonStyle(.borderless)
        }
    }

    private var handleSection: some View {
        Section {
            HStack(spacing: 4) {
                Text(verbatim: "@").foregroundStyle(.secondary)
                TextField("handle", text: $model.typed)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .keyboardType(.asciiCapable)
                    .submitLabel(.done)
                    .disabled(!available || changeableAt != nil || model.saving)
            }
        } header: {
            Text(StellarEditProfileModel.handleHeader)
        } footer: {
            if let changeableAt {
                Paragraph(verbatim: StellarEditProfileModel.cooldownNote(changeableAt))
            } else {
                VStack(alignment: .leading, spacing: 6) {
                    switch StellarEditProfileModel.note(model.check) {
                    case .hint:
                        Paragraph("Handle is lowercase letters, numbers and underscores, 3–20 characters.")
                    case .checking:
                        HStack(spacing: 6) {
                            ProgressView().controlSize(.mini)
                            Text(StellarEditProfileModel.checking)
                        }
                    case .available:
                        Label { Text(StellarEditProfileModel.availableNote) } icon: { Image(systemName: "checkmark.circle.fill") }
                            .foregroundStyle(Color.positive)
                    case .unavailable(let why), .failed(let why):
                        InlineError(message: why)
                    }
                    // Before a change is saved: once made, the handle can't change again for a day.
                    if model.canSave(profiles, now: Date()) {
                        Paragraph(StellarEditProfileModel.onceADayNote)
                    }
                }
            }
        }
    }
}

/// Edit Profile's form: the handle typed and its availability check, Save Profile, and the photo's changes, each with
/// its busy state and what went wrong in plain words (`LiteErrorText`). The views read it; tests drive it with a
/// session's profiles.
@MainActor
@Observable
final class StellarEditProfileModel {
    /// The availability check of the handle typed.
    enum Check: Equatable {
        /// Nothing to check: nothing typed, or the profile's own handle.
        case idle
        /// Waiting for the typing to stop, or asking the server: the handle (normalised).
        case checking(String)
        /// Checked: the handle (as typed, when the phone's own format rule refused it), and what the check said.
        case done(String, ProfileStore.HandleCheck)
        /// The server couldn't be asked: the handle, and why. Save Profile still asks it, and it decides.
        case failed(String, String)
    }

    /// What the line under the handle field says.
    enum Note: Equatable {
        /// The format rule, before anything is checked.
        case hint
        case checking
        case available
        /// Why the handle can't be had, in plain words.
        case unavailable(String)
        /// Why it couldn't be checked.
        case failed(String)
    }

    /// The handle field.
    var typed = ""
    private(set) var check: Check = .idle
    private(set) var saving = false
    private(set) var photoBusy = false
    /// What went wrong with the last save or photo change.
    private(set) var error: String?
    /// What the last save or photo change did.
    private(set) var notice: String?
    /// Save Profile was tapped with the field emptied: the screen asks before the handle is cleared.
    var confirmingClear = false
    /// How long the typing must stop before the server is asked.
    @ObservationIgnored var debounce: Duration = .milliseconds(400)
    @ObservationIgnored private var checking: Task<Void, Never>?
    @ObservationIgnored private var started = false
    /// The field holds the profile's handle as it was read, untouched since.
    @ObservationIgnored private var untouched = true

    /// Starts the field from the profile's own handle, once; `again` after the profile is read anew, while the field is
    /// still as it was started.
    func start(_ profiles: ProfileStore?, again: Bool = false) {
        guard !started || (again && untouched) else { return }
        started = true
        let handle = profiles?.own?.handle ?? ""
        if typed != handle { typed = handle }
        untouched = true
        check = .idle
    }

    /// The field changed: a handle the phone's own format rule refuses says so at once; any other is checked by the
    /// server once the typing has stopped for `debounce`, only for the latest text. Nothing typed, or the profile's own
    /// handle, asks nothing.
    func typedChanged(_ profiles: ProfileStore?) {
        checking?.cancel()
        checking = nil
        // Something new typed: what the last save said goes. The field set back to the profile's handle (after a save,
        // or a read) keeps it.
        if typed != (profiles?.own?.handle ?? "") {
            untouched = false
            if !saving { error = nil; notice = nil }
        }
        let trimmed = typed.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return check = .idle }
        guard let handle = ProfileStore.handle(typed) else { return check = .done(trimmed, .unavailable(.format)) }
        guard let profiles, handle != profiles.own?.handle else { return check = .idle }
        check = .checking(handle)
        let wait = debounce
        checking = Task { [weak self] in
            guard (try? await Task.sleep(for: wait)) != nil else { return }
            await self?.checkNow(handle, profiles)
        }
    }

    /// Asks the server whether `handle` could be the account's (`ProfileStore.handleAvailability`); an answer for text
    /// no longer in the field is dropped.
    func checkNow(_ handle: String, _ profiles: ProfileStore) async {
        do {
            let answer = try await profiles.handleAvailability(handle)
            guard !Task.isCancelled, ProfileStore.handle(typed) == handle else { return }
            check = .done(handle, answer)
        } catch {
            guard !Task.isCancelled, ProfileStore.handle(typed) == handle else { return }
            check = .failed(handle, LiteErrorText.describe(error))
        }
    }

    /// The screen closed: a check still waiting is dropped.
    func stop() {
        checking?.cancel()
        checking = nil
    }

    /// Whether Save Profile can be tapped now (`canSave(available:busy:typed:own:check:coolingDown:)`).
    func canSave(_ profiles: ProfileStore?, now: Date) -> Bool {
        Self.canSave(available: profiles?.isAvailable ?? false, busy: saving || photoBusy, typed: typed, own: profiles?.own?.handle,
                     check: check, coolingDown: Self.changeableAt(profiles?.own, now: now) != nil)
    }

    /// Saves the handle typed (`ProfileStore.save(handle:)`), or clears it when the field is empty. A clear asks first
    /// (`confirmingClear`) and goes ahead only once confirmed (`clearConfirmed`): the handle can't be set again for a day.
    func save(_ profiles: ProfileStore?, clearConfirmed: Bool = false) async {
        guard let profiles, canSave(profiles, now: Date()) else { return }
        if Self.clears(typed: typed, own: profiles.own?.handle), !clearConfirmed {
            confirmingClear = true
            return
        }
        confirmingClear = false
        checking?.cancel()
        saving = true
        error = nil
        notice = nil
        defer { saving = false }
        do {
            try await profiles.save(handle: typed)
            let handle = profiles.own?.handle ?? ""
            if typed != handle { typed = handle }
            untouched = true
            check = .idle
            notice = liteTr(Self.saved)
            Haptics.success()
        } catch where isUserCancellation(error) {
            // The passkey prompt was closed: nothing was saved.
        } catch {
            self.error = LiteErrorText.describe(error)
        }
    }

    /// The photo picked: read, re-encoded as a JPEG of at most 512 pixels a side with nothing but the picture in it
    /// (`UIImage.avatarJPEG`: no location, no camera details), then uploaded and saved.
    func setPhoto(_ item: PhotosPickerItem, _ profiles: ProfileStore?) async {
        guard profiles != nil, !photoBusy else { return }
        photoBusy = true
        defer { photoBusy = false }
        guard let data = try? await item.loadTransferable(type: Data.self), let image = UIImage(data: data), let jpeg = image.avatarJPEG() else {
            notice = nil
            error = tr("That image could not be read. Try another.")
            return
        }
        await upload(jpeg, profiles)
    }

    /// Saves `jpeg` as the profile's photo (`ProfileStore.setAvatar`).
    func upload(_ jpeg: Data, _ profiles: ProfileStore?) async {
        guard let profiles else { return }
        error = nil
        notice = nil
        do {
            try await profiles.setAvatar(jpeg: jpeg)
            notice = tr("Photo updated.")
            Haptics.success()
        } catch where isUserCancellation(error) {
            // The passkey prompt was closed: nothing was saved.
        } catch {
            self.error = LiteErrorText.describe(error)
        }
    }

    /// Remove Photo (`ProfileStore.removeAvatar`).
    func removePhoto(_ profiles: ProfileStore?) async {
        guard let profiles, !photoBusy else { return }
        photoBusy = true
        error = nil
        notice = nil
        defer { photoBusy = false }
        do {
            try await profiles.removeAvatar()
            notice = liteTr(Self.photoRemoved)
        } catch where isUserCancellation(error) {
            // The passkey prompt was closed: the photo stays.
        } catch {
            self.error = LiteErrorText.describe(error)
        }
    }

    // MARK: - What the screen shows

    /// Whether Save Profile can be tapped: profiles available, nothing under way, the handle free to change, and the
    /// field holding a change, either a handle the server said is free (or couldn't say: the save asks it again, and it
    /// decides), or nothing at all, which clears the handle the profile has.
    static func canSave(available: Bool, busy: Bool, typed: String, own: String?, check: Check, coolingDown: Bool) -> Bool {
        guard available, !busy, !coolingDown else { return false }
        guard let handle = ProfileStore.handle(typed) else {
            return typed.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && own != nil
        }
        guard handle != own else { return false }
        switch check {
        case .done(handle, .available), .failed(handle, _): return true
        default: return false
        }
    }

    /// Whether saving the field clears the profile's handle: nothing typed, where the profile has one.
    static func clears(typed: String, own: String?) -> Bool {
        typed.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && own != nil
    }

    /// The line under the handle field for `check`: the server's reasons in plain words (`LiteErrorText.handle`).
    static func note(_ check: Check) -> Note {
        switch check {
        case .idle: .hint
        case .checking: .checking
        case .done(_, .available): .available
        case .done(_, .unavailable(let reason)): .unavailable(LiteErrorText.handle(reason))
        case .failed(_, let why): .failed(why)
        }
    }

    /// When the handle may change again, while that is still to come; nil when it may change now, or the server didn't
    /// say.
    static func changeableAt(_ own: StellarProfile?, now: Date) -> Date? {
        guard let text = own?.handleChangeableAt, let date = StellarFormat.date(text), date > now else { return nil }
        return date
    }

    /// Whether the screen says DyorHQ hid the profile from everyone else.
    static func showsHiddenNote(_ own: StellarProfile?) -> Bool { own?.hidden == true }

    /// Why nothing can be saved here, as the note at the top of the screen says it.
    enum Unavailable: Equatable {
        /// The account's Stellar session has no profiles: Stellar isn't set up for the account on this iPhone, or it
        /// signed out of Stellar here (`LiteSession.profiles` nil).
        case notOnThisIPhone
        /// DyorHQ's server has no profiles yet (`ProfileStore.isAvailable` false).
        case notYet

        var note: LocalizedStringResource {
            switch self {
            case .notOnThisIPhone: StellarEditProfileModel.notSetUpNote
            case .notYet: StellarEditProfileModel.unavailableNote
            }
        }
    }

    /// Why the screen can't save, from `profiles` (the account's Stellar session's): no profiles at all, a server
    /// without them, or nil when it can.
    static func unavailable(_ profiles: ProfileStore?) -> Unavailable? {
        guard let profiles else { return .notOnThisIPhone }
        return profiles.isAvailable ? nil : .notYet
    }

    /// "You can change your handle again after …", in the app's language.
    static func cooldownNote(_ date: Date) -> String {
        let when = date.formatted(Date.FormatStyle(date: .abbreviated, time: .shortened, locale: LiteL10n.locale))
        return liteTr(LocalizedStringResource("You can change your handle again after \(when).", table: "StellarProfile", comment: "Edit Profile on Stellar, under the @handle field: the handle changes once a day, and this is when it may change next. The value is a date and time (Nov 23, 2026, 9:41 AM)"))
    }

    static let title = LocalizedStringResource("Edit Profile", table: "StellarProfile", comment: "The title of the screen that changes the Stellar account's public @handle and photo, opened from the top of Profile")
    static let handleHeader = LocalizedStringResource("Handle", table: "StellarProfile", comment: "[tight] Edit Profile on Stellar: the header over the field of the account's public @handle, a unique user name")
    static let removePhoto = LocalizedStringResource("Remove Photo", table: "StellarProfile", comment: "Edit Profile on Stellar: removes the account's public photo (its handle stays)")
    static let photoRemoved = LocalizedStringResource("Photo removed.", table: "StellarProfile", comment: "Edit Profile on Stellar, after Remove Photo: the account's public photo is gone")
    static let saved = LocalizedStringResource("Profile saved.", table: "StellarProfile", comment: "Edit Profile on Stellar, after Save Profile: the account's public @handle is saved (or cleared)")
    static let checking = LocalizedStringResource("Checking availability…", table: "StellarProfile", comment: "Edit Profile on Stellar, under the @handle field while DyorHQ checks whether the handle typed is free")
    static let availableNote = LocalizedStringResource("This handle is available.", table: "StellarProfile", comment: "Edit Profile on Stellar, under the @handle field: no other account has the handle typed and it is allowed, so it can be saved")
    static let publicNote = LocalizedStringResource("Your handle and photo are public: people see them beside your launches and trades on DyorHQ.", table: "StellarProfile", comment: "Edit Profile on Stellar, under Save Profile: who sees the account's handle and photo. DyorHQ is never translated")
    // Read by `Unavailable.note`, which isn't on the main actor; a LocalizedStringResource is Sendable.
    nonisolated static let unavailableNote = LocalizedStringResource("Profiles aren't available on DyorHQ yet, so your handle and photo can't be saved for now. Your short Stellar address shows in their place.", table: "StellarProfile", comment: "Edit Profile on Stellar, at the top while DyorHQ's server doesn't offer profiles yet: why Save Profile and the photo buttons are off (nothing can be saved until profiles are there), and that the account's shortened Stellar address (GABC…WXYZ) shows wherever a handle would. DyorHQ and Stellar are never translated")
    nonisolated static let notSetUpNote = LocalizedStringResource("Your handle and photo can be changed once Stellar is set up for your account on this iPhone. If you signed out of Stellar here, sign in again first.", table: "StellarProfile", comment: "Edit Profile on Stellar, at the top when the account isn't set up on Stellar on this iPhone, or was signed out of Stellar on it: why Save Profile and the photo buttons are off, and what to do (set up Stellar, or sign in to it again, on this iPhone). Stellar is never translated")
    static let onceADayNote = LocalizedStringResource("You can change your handle once a day.", table: "StellarProfile", comment: "Edit Profile on Stellar, under the @handle field once the handle typed can be saved: after a change (a clear included), the handle can't change again for 24 hours")
    static let clearTitle = LocalizedStringResource("Clear your handle?", table: "StellarProfile", comment: "Edit Profile on Stellar: the title of the confirmation asked when the user saves with the @handle field emptied, which removes the account's public handle")
    static let clearMessage = LocalizedStringResource("Your short Stellar address will show in its place, and you can't set a handle again for a day.", table: "StellarProfile", comment: "Edit Profile on Stellar, in the confirmation before the account's public @handle is cleared: its shortened Stellar address (GABC…WXYZ) shows wherever the handle did, and no new handle can be set for 24 hours. Stellar is never translated")
    static let clearButton = LocalizedStringResource("Clear Handle", table: "StellarProfile", comment: "Edit Profile on Stellar: the destructive button of the confirmation that removes the account's public @handle")
    static let hiddenNote = LocalizedStringResource("DyorHQ has hidden your profile from other people. You still see it here.", table: "StellarProfile", comment: "Edit Profile on Stellar, when DyorHQ's moderation hid the account's handle and photo from everyone else; the account's owner still sees them. DyorHQ is never translated")
}
#endif
