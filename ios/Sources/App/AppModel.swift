import Foundation
import SwiftUI
import UIKit

enum WorkspaceTab: Hashable {
    case applications
    case inbox
    case settings
}

enum SetupStatusLoadState: Equatable {
    case notChecked
    case loading
    case available
    case unsupported
    case unavailable
}

@MainActor
final class AppModel: ObservableObject {
    static let defaultServerAddress = MobileAPIClient.defaultServerAddress
    private static let serverAddressKey = "dossier.mobile.server-address"
    private static let welcomeSeenPrefix = "dossier.mobile.welcome-seen.v1."

    @Published private(set) var session: StoredSession?
    @Published private(set) var applications: [ApplicationRecord] = []
    @Published private(set) var profile: JSONValue?
    @Published private(set) var profileBasics: MobileProfileBasics?
    @Published private(set) var profileReadyOverride: Bool?
    @Published private(set) var captureItems: [CaptureOutboxItem] = []
    @Published private(set) var serverCaptures: [CaptureRecord] = []
    @Published private(set) var nextCursor: String?
    @Published private(set) var nextCaptureCursor: String?
    @Published private(set) var isLoading = false
    @Published private(set) var isLoadingMore = false
    @Published private(set) var isLoadingCaptures = false
    @Published private(set) var isLoadingMoreCaptures = false
    @Published private(set) var isRefreshingProfile = false
    @Published private(set) var isSigningIn = false
    @Published private(set) var isSyncingCaptures = false
    @Published private(set) var applicationsSavedAt: Date?
    @Published private(set) var profileSavedAt: Date?
    @Published private(set) var capturesSavedAt: Date?
    @Published private(set) var setupStatus: MobileSetupStatus?
    @Published private(set) var setupStatusLoadState: SetupStatusLoadState = .notChecked
    @Published private(set) var isWelcomePresented = false
    @Published var selectedWorkspaceTab: WorkspaceTab = .applications
    @Published var errorMessage: String?
    @Published private(set) var serverAddress: String

    private let tokenStore = SessionTokenStore()
    private let cacheStore = LocalCacheStore()
    let outboxStore = CaptureOutboxStore()
    private let sharedDefaults = UserDefaults(suiteName: CaptureOutboxStore.appGroupIdentifier)
    private let defaults = UserDefaults.standard
    private var signInAttempt: UUID?
    private var profileBasicsRevision = 0

    init() {
        let address = defaults.string(forKey: Self.serverAddressKey) ?? Self.defaultServerAddress
        serverAddress = address
        sharedDefaults?.set(address, forKey: Self.serverAddressKey)
        session = tokenStore.load()
        outboxStore.recoverInterruptedUploads()
        reloadOutbox()
        if let session {
            restoreCache(for: session)
        }
    }

    var isSignedIn: Bool { session != nil }

    var setupGuideURL: URL? {
        try? MobileAPIClient(serverAddress: serverAddress).setupGuideURL
    }

    func signIn(password: String) async {
        guard session == nil, !isSigningIn else { return }
        let attempt = UUID()
        signInAttempt = attempt
        errorMessage = nil
        isSigningIn = true
        defer {
            if signInAttempt == attempt {
                signInAttempt = nil
                isSigningIn = false
            }
        }
        do {
            let client = try MobileAPIClient(serverAddress: serverAddress)
            let response = try await client.login(password: password, deviceName: UIDevice.current.localizedModel)
            guard signInAttempt == attempt else { return }
            guard !response.accessToken.isEmpty, response.expiresAt > Date() else {
                throw MobileAPIError.invalidResponse
            }
            let newSession = StoredSession(accessToken: response.accessToken, expiresAt: response.expiresAt)
            guard tokenStore.save(newSession) else {
                throw MobileAPIError.network("The sign-in token could not be stored in Keychain. Check the app's Keychain entitlement and try again.")
            }
            session = newSession
            restoreCache(for: newSession)
            presentWelcomeIfNeeded()
        } catch {
            guard signInAttempt == attempt else { return }
            errorMessage = error.localizedDescription
        }
    }

    func presentWelcomeIfNeeded() {
        guard isSignedIn, !isWelcomePresented, !defaults.bool(forKey: welcomeSeenKey) else { return }
        isWelcomePresented = true
    }

    func reopenWelcome() {
        guard isSignedIn else { return }
        isWelcomePresented = true
        Task { await refreshSetupStatus() }
    }

    func dismissWelcome() {
        guard isWelcomePresented else { return }
        defaults.set(true, forKey: welcomeSeenKey)
        isWelcomePresented = false
    }

    func navigateFromWelcome(to tab: WorkspaceTab) {
        selectedWorkspaceTab = tab
        dismissWelcome()
    }

    func refreshSetupStatus() async {
        guard let session else { return }
        setupStatus = nil
        setupStatusLoadState = .loading
        do {
            let result = try await MobileAPIClient(serverAddress: serverAddress).setupStatus(token: session.accessToken)
            guard isCurrent(session) else { return }
            if let result {
                setupStatus = result
                setupStatusLoadState = .available
            } else {
                setupStatus = nil
                setupStatusLoadState = .unsupported
            }
        } catch {
            guard isCurrent(session) else { return }
            setupStatus = nil
            setupStatusLoadState = .unavailable
            if let apiError = error as? MobileAPIError, apiError.statusCode == 401 {
                handle(error, for: session)
            }
        }
    }

    func signOut() async {
        guard let session else { return }
        do {
            let client = try MobileAPIClient(serverAddress: serverAddress)
            try await client.logout(token: session.accessToken)
        } catch {
            guard isCurrent(session) else { return }
            // Local sign-out still removes the credential. Explain that server revocation failed.
            errorMessage = "This device is signed out. The server could not confirm session revocation: \(error.localizedDescription)"
        }
        guard isCurrent(session) else { return }
        clearSession(session)
        reloadOutbox()
    }

    func updateServerAddress(_ value: String) {
        let cleaned = value.trimmingCharacters(in: .whitespacesAndNewlines).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        do { _ = try MobileAPIClient(serverAddress: cleaned) }
        catch { errorMessage = error.localizedDescription; return }
        guard cleaned != serverAddress else { return }
        signInAttempt = nil
        isSigningIn = false
        if let session {
            clearSession(session)
            errorMessage = "Server address changed. Sign in again to continue."
        }
        serverAddress = cleaned
        defaults.set(cleaned, forKey: Self.serverAddressKey)
        sharedDefaults?.set(cleaned, forKey: Self.serverAddressKey)
        reloadOutbox()
    }

    func refreshWorkspace() async {
        await refreshApplications()
        await refreshProfile()
        await refreshCaptures()
    }

    func refreshApplications() async {
        guard let session else { return }
        isLoading = applications.isEmpty
        defer { if isCurrent(session) { isLoading = false } }
        do {
            let page = try await MobileAPIClient(serverAddress: serverAddress).applications(cursor: nil, token: session.accessToken)
            guard isCurrent(session) else { return }
            applications = page.items
            nextCursor = page.nextCursor
            applicationsSavedAt = Date()
            cacheStore.saveApplications(applications, serverAddress: serverAddress, token: session.accessToken)
        } catch {
            handle(error, for: session)
        }
    }

    func loadMoreApplications() async {
        guard let session, let cursor = nextCursor, !isLoadingMore else { return }
        isLoadingMore = true
        defer { if isCurrent(session) { isLoadingMore = false } }
        do {
            let page = try await MobileAPIClient(serverAddress: serverAddress).applications(cursor: cursor, token: session.accessToken)
            guard isCurrent(session) else { return }
            let known = Set(applications.map(\.id))
            applications += page.items.filter { !known.contains($0.id) }
            nextCursor = page.nextCursor
            applicationsSavedAt = Date()
            cacheStore.saveApplications(applications, serverAddress: serverAddress, token: session.accessToken)
        } catch {
            handle(error, for: session)
        }
    }

    func refreshCaptures() async {
        guard let session else { return }
        isLoadingCaptures = serverCaptures.isEmpty
        defer { if isCurrent(session) { isLoadingCaptures = false } }
        do {
            let page = try await MobileAPIClient(serverAddress: serverAddress).captures(cursor: nil, token: session.accessToken)
            guard isCurrent(session) else { return }
            serverCaptures = page.items
            nextCaptureCursor = page.nextCursor
            capturesSavedAt = Date()
            cacheStore.saveCaptures(serverCaptures, serverAddress: serverAddress, token: session.accessToken)
        } catch {
            handle(error, for: session)
        }
    }

    func loadMoreCaptures() async {
        guard let session, let cursor = nextCaptureCursor, !isLoadingMoreCaptures else { return }
        isLoadingMoreCaptures = true
        defer { if isCurrent(session) { isLoadingMoreCaptures = false } }
        do {
            let page = try await MobileAPIClient(serverAddress: serverAddress).captures(cursor: cursor, token: session.accessToken)
            guard isCurrent(session) else { return }
            let known = Set(serverCaptures.map(\.id))
            serverCaptures += page.items.filter { !known.contains($0.id) }
            nextCaptureCursor = page.nextCursor
            capturesSavedAt = Date()
            cacheStore.saveCaptures(serverCaptures, serverAddress: serverAddress, token: session.accessToken)
        } catch {
            handle(error, for: session)
        }
    }

    func refreshProfile() async {
        guard let session else { return }
        let basicsRevisionAtStart = profileBasicsRevision
        isRefreshingProfile = true
        defer { if isCurrent(session) { isRefreshingProfile = false } }
        do {
            let fetchedProfile = try await MobileAPIClient(serverAddress: serverAddress).profile(token: session.accessToken)
            guard isCurrent(session) else { return }
            var currentProfile = fetchedProfile
            if basicsRevisionAtStart == profileBasicsRevision {
                let basics = MobileProfileBasics(profile: fetchedProfile)
                profileBasics = basics
                profileReadyOverride = !basics.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            } else if let profileBasics, case .object(var fields) = currentProfile {
                fields["basics"] = profileBasics.jsonValue
                currentProfile = .object(fields)
            }
            profile = currentProfile
            profileSavedAt = Date()
            cacheStore.saveProfile(currentProfile, serverAddress: serverAddress, token: session.accessToken)
        } catch {
            handle(error, for: session)
        }
    }

    func fetchProfileBasics() async throws -> MobileProfileBasics {
        guard let session else { throw MobileAPIError.missingSession }
        do {
            let basics = try await MobileAPIClient(serverAddress: serverAddress).profileBasics(token: session.accessToken)
            guard isCurrent(session) else { throw MobileAPIError.missingSession }
            profileBasicsRevision += 1
            profileBasics = basics
            profileReadyOverride = !basics.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            updateCachedProfileBasics(basics, session: session)
            return basics
        } catch let error as MobileAPIError where error.statusCode == 401 {
            throw expireSessionIfCurrent(session)
        }
    }

    func saveProfileBasics(_ draft: MobileProfileBasics, comparedTo baseline: MobileProfileBasics) async throws -> MobileProfileBasics {
        guard let session else { throw MobileAPIError.missingSession }
        let patch = MobileProfileBasicsPatch(draft: draft, comparedTo: baseline)
        guard !patch.isEmpty else { return baseline }
        do {
            let basics = try await MobileAPIClient(serverAddress: serverAddress).updateProfileBasics(patch, token: session.accessToken)
            guard isCurrent(session) else { throw MobileAPIError.missingSession }
            profileBasicsRevision += 1
            profileBasics = basics
            profileReadyOverride = !basics.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            if let status = setupStatus {
                setupStatus = MobileSetupStatus(
                    profileReady: profileReadyOverride ?? false,
                    aiConfigured: status.aiConfigured,
                    setupInProgress: status.setupInProgress
                )
            }
            updateCachedProfileBasics(basics, session: session)
            return basics
        } catch let error as MobileAPIError where error.statusCode == 401 {
            throw expireSessionIfCurrent(session)
        }
    }

    func refreshApplicationDetail(id: String) async -> ApplicationRecord? {
        guard let session else { return nil }
        do {
            let record = try await fetchApplicationDetail(id: id)
            return isCurrent(session) ? record : nil
        } catch {
            handle(error, for: session)
            return nil
        }
    }

    func fetchApplicationDetail(id: String) async throws -> ApplicationRecord {
        guard let session else { throw MobileAPIError.missingSession }
        do {
            let record = try await MobileAPIClient(serverAddress: serverAddress).application(id: id, token: session.accessToken)
            guard isCurrent(session) else { throw MobileAPIError.missingSession }
            upsertApplication(record)
            return record
        } catch let error as MobileAPIError where error.statusCode == 401 {
            throw expireSessionIfCurrent(session)
        }
    }

    func updateApplicationStatus(id: String, expectedUpdatedAt: String, status: ApplicationStatus) async throws -> ApplicationRecord {
        guard let session else { throw MobileAPIError.missingSession }
        do {
            let record = try await MobileAPIClient(serverAddress: serverAddress).updateApplicationStatus(
                id: id,
                expectedUpdatedAt: expectedUpdatedAt,
                status: status,
                token: session.accessToken
            )
            guard isCurrent(session) else { throw MobileAPIError.missingSession }
            upsertApplication(record)
            return record
        } catch let error as MobileAPIError where error.statusCode == 401 {
            throw expireSessionIfCurrent(session)
        }
    }

    func createApplicationNote(id: String, body: String) async throws -> ApplicationNote {
        guard let session else { throw MobileAPIError.missingSession }
        do {
            let note = try await MobileAPIClient(serverAddress: serverAddress).createApplicationNote(id: id, body: body, token: session.accessToken)
            guard isCurrent(session) else { throw MobileAPIError.missingSession }
            upsertApplicationNote(note, applicationID: id)
            return note
        } catch let error as MobileAPIError where error.statusCode == 401 {
            throw expireSessionIfCurrent(session)
        }
    }

    func updateApplicationNote(id: String, noteID: String, body: String, expectedUpdatedAt: String) async throws -> ApplicationNote {
        guard let session else { throw MobileAPIError.missingSession }
        do {
            let note = try await MobileAPIClient(serverAddress: serverAddress).updateApplicationNote(
                id: id,
                noteID: noteID,
                body: body,
                expectedUpdatedAt: expectedUpdatedAt,
                token: session.accessToken
            )
            guard isCurrent(session) else { throw MobileAPIError.missingSession }
            upsertApplicationNote(note, applicationID: id)
            return note
        } catch let error as MobileAPIError where error.statusCode == 401 {
            throw expireSessionIfCurrent(session)
        }
    }

    func deleteApplicationNote(id: String, noteID: String, expectedUpdatedAt: String) async throws {
        guard let session else { throw MobileAPIError.missingSession }
        do {
            try await MobileAPIClient(serverAddress: serverAddress).deleteApplicationNote(
                id: id,
                noteID: noteID,
                expectedUpdatedAt: expectedUpdatedAt,
                token: session.accessToken
            )
            guard isCurrent(session) else { throw MobileAPIError.missingSession }
            if let index = applications.firstIndex(where: { $0.id == id }) {
                applications[index].notes.removeAll { $0.id == noteID }
                applicationsSavedAt = Date()
                cacheStore.saveApplications(applications, serverAddress: serverAddress, token: session.accessToken)
            }
        } catch let error as MobileAPIError where error.statusCode == 401 {
            throw expireSessionIfCurrent(session)
        }
    }

    func syncPendingCaptures() async {
        guard let session, !isSyncingCaptures else { return }
        isSyncingCaptures = true
        defer { if isCurrent(session) { isSyncingCaptures = false } }
        let items = outboxStore.retryable(serverAddress: serverAddress)
        var didUpload = false
        for item in items {
            outboxStore.markUploading(item.id)
            do {
                let result = try await MobileAPIClient(serverAddress: serverAddress).createCapture(item.payload, token: session.accessToken)
                guard isCurrent(session) else { return }
                outboxStore.markSavedToDossier(item.id, capture: result)
                upsertServerCapture(result)
                didUpload = true
            } catch let error as MobileAPIError where error.statusCode == 401 {
                guard isCurrent(session) else { return }
                outboxStore.markNeedsSignIn(item.id, reason: "Sign in again to upload this saved capture.")
                clearSession(session)
                return
            } catch {
                guard isCurrent(session) else { return }
                outboxStore.markRetryNeeded(item.id, reason: error.localizedDescription)
            }
        }
        reloadOutbox()
        if didUpload { await refreshCaptures() }
    }

    func reloadOutbox() {
        captureItems = outboxStore.all(serverAddress: serverAddress)
    }

    func removeCapture(_ item: CaptureOutboxItem) {
        outboxStore.delete(item.id)
        reloadOutbox()
    }

    func dismissError() { errorMessage = nil }

    private func restoreCache(for session: StoredSession) {
        if let snapshot = cacheStore.applicationSnapshot(serverAddress: serverAddress, token: session.accessToken) {
            applications = snapshot.items
            applicationsSavedAt = snapshot.savedAt
        }
        if let snapshot = cacheStore.profileSnapshot(serverAddress: serverAddress, token: session.accessToken) {
            profile = snapshot.profile
            profileSavedAt = snapshot.savedAt
            let basics = MobileProfileBasics(profile: snapshot.profile)
            profileBasicsRevision += 1
            profileBasics = basics
            profileReadyOverride = !basics.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        if let snapshot = cacheStore.captureSnapshot(serverAddress: serverAddress, token: session.accessToken) {
            serverCaptures = snapshot.items
            capturesSavedAt = snapshot.savedAt
        }
    }

    private var welcomeSeenKey: String {
        let normalized = Self.normalizedServerAddress(serverAddress)
        return Self.welcomeSeenPrefix + normalized
    }

    private static func normalizedServerAddress(_ value: String) -> String {
        guard var components = URLComponents(string: value.trimmingCharacters(in: .whitespacesAndNewlines)),
              let scheme = components.scheme?.lowercased(),
              let host = components.host?.lowercased() else {
            return value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        }
        components.scheme = scheme
        components.host = host
        components.query = nil
        components.fragment = nil
        components.path = components.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        return components.string ?? value.lowercased()
    }

    private func upsertServerCapture(_ capture: CaptureRecord) {
        serverCaptures.removeAll { $0.id == capture.id }
        serverCaptures.insert(capture, at: 0)
        serverCaptures.sort { $0.updatedAt > $1.updatedAt }
        capturesSavedAt = Date()
        if let session {
            cacheStore.saveCaptures(serverCaptures, serverAddress: serverAddress, token: session.accessToken)
        }
    }

    private func updateCachedProfileBasics(_ basics: MobileProfileBasics, session: StoredSession) {
        guard case .object(var fields)? = profile else { return }
        fields["basics"] = basics.jsonValue
        profile = .object(fields)
        profileSavedAt = Date()
        cacheStore.saveProfile(.object(fields), serverAddress: serverAddress, token: session.accessToken)
    }

    private func upsertApplication(_ record: ApplicationRecord) {
        if let index = applications.firstIndex(where: { $0.id == record.id }) {
            applications[index] = record
        } else {
            applications.append(record)
        }
        applicationsSavedAt = Date()
        if let session {
            cacheStore.saveApplications(applications, serverAddress: serverAddress, token: session.accessToken)
        }
    }

    private func upsertApplicationNote(_ note: ApplicationNote, applicationID: String) {
        guard let index = applications.firstIndex(where: { $0.id == applicationID }) else { return }
        applications[index].notes.removeAll { $0.id == note.id }
        applications[index].notes.append(note)
        applications[index].notes.sort { $0.createdAt < $1.createdAt }
        applicationsSavedAt = Date()
        if let session {
            cacheStore.saveApplications(applications, serverAddress: serverAddress, token: session.accessToken)
        }
    }

    private func isCurrent(_ requestSession: StoredSession) -> Bool {
        session?.accessToken == requestSession.accessToken
    }

    private func handle(_ error: Error, for session: StoredSession) {
        guard isCurrent(session) else { return }
        if let apiError = error as? MobileAPIError, apiError.statusCode == 401 {
            _ = expireSessionIfCurrent(session)
        } else {
            errorMessage = error.localizedDescription
        }
    }

    private func expireSessionIfCurrent(_ session: StoredSession) -> MobileAPIError {
        guard isCurrent(session) else { return .missingSession }
        clearSession(session)
        errorMessage = MobileAPIError.expiredSession.localizedDescription
        return .expiredSession
    }

    private func clearSession(_ session: StoredSession) {
        cacheStore.clear(serverAddress: serverAddress, token: session.accessToken)
        tokenStore.clear()
        self.session = nil
        isWelcomePresented = false
        isLoading = false
        isLoadingMore = false
        isLoadingCaptures = false
        isLoadingMoreCaptures = false
        isRefreshingProfile = false
        isSyncingCaptures = false
        applications = []
        profile = nil
        profileBasicsRevision += 1
        profileBasics = nil
        profileReadyOverride = nil
        setupStatus = nil
        setupStatusLoadState = .notChecked
        serverCaptures = []
        applicationsSavedAt = nil
        profileSavedAt = nil
        capturesSavedAt = nil
        nextCursor = nil
        nextCaptureCursor = nil
    }
}
