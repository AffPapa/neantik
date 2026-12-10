import Testing
@testable import NeAntik

struct FirstProfileBootstrapTests {
    @Test
    func emptyWorkspaceCreatesPermanentDirectProfileDefaults() throws {
        let profile = try #require(
            FirstProfileBootstrap.makeProfile(existingProfiles: [])
        )

        #expect(profile.name == "Основной профиль")
        #expect(profile.proxy == nil)
        #expect(profile.privacyPolicy == .balanced && profile.fontPolicy == .native)
        #expect(profile.startURL == BrowserProfile.defaultStartURL)
        #expect(!profile.isArchived)
        #expect(!profile.isPinned)
        #expect(profile.lastLaunchedAt == nil)
        #expect(BrowserProfile.isValidName(profile.name))
        #expect(FirstProfileBootstrap.routeSummary == "Прямое подключение")
    }

    @Test
    func liteFirstOpenStartsWithBlankPageAndDirectSystemWebKit() throws {
        let profile = try #require(FirstProfileBootstrap.makeProfile(existingProfiles: [], engine: .webkit))
        #expect(profile.engine == .webkit)
        #expect(profile.webKitRuntimeGeneration == .system)
        #expect(profile.startURL == "about:blank")
        #expect(profile.proxy == nil)
        #expect(profile.startupMode == .startPage)
        #expect(profile.privacyPolicy == .legacy && profile.fontPolicy == .native)
        #expect(FirstProfileBootstrap.makeProfile(existingProfiles: [profile], engine: .webkit) == nil)
    }

    @Test
    func nonEmptyWorkspaceDoesNotCreateAnotherFirstProfile() {
        let existing = BrowserProfile(name: "Существующий")

        #expect(
            FirstProfileBootstrap.makeProfile(
                existingProfiles: [existing]
            ) == nil
        )
    }

    @Test
    func independentlyCreatedFirstProfilesAreNewIdentityInstances() throws {
        let first = try #require(
            FirstProfileBootstrap.makeProfile(existingProfiles: [])
        )
        let second = try #require(
            FirstProfileBootstrap.makeProfile(existingProfiles: [])
        )

        #expect(first.id != second.id)
        #expect(
            first.identity.issuanceVersion ==
                BrowserIdentityIssuancePolicy.currentVersion
        )
        #expect(
            second.identity.issuanceVersion ==
                BrowserIdentityIssuancePolicy.currentVersion
        )
    }

    @Test
    func readyRuntimeOffersTheTruthfulCreateAndOpenAction() {
        let presentation = FirstProfileOnboardingPresentation.resolve(
            runtimeAvailability: .ready,
            isCreatingProfile: false
        )

        #expect(presentation.primaryAction == .createAndOpen)
        #expect(presentation.primaryTitle == "Сразу создать и открыть без прокси")
        #expect(presentation.primaryIsEnabled)
        #expect(presentation.statusMessage == nil)
    }

    @Test
    func resolvingRuntimeNeverPromisesToOpen() {
        let presentation = FirstProfileOnboardingPresentation.resolve(
            runtimeAvailability: .resolving,
            isCreatingProfile: false
        )

        #expect(presentation.primaryAction == .unavailable)
        #expect(!presentation.primaryIsEnabled)
        #expect(!presentation.primaryTitle.contains("открыть"))
        #expect(presentation.statusMessage?.contains("Проверяем") == true)
    }

    @Test(arguments: [
        BrowserRuntimeAvailability.missing,
        BrowserRuntimeAvailability.invalid(message: "Повреждён файл"),
        BrowserRuntimeAvailability.invalid(message: "   "),
    ])
    func unavailableRuntimeOffersRetryWithoutFalseOpenPromise(
        availability: BrowserRuntimeAvailability
    ) {
        let presentation = FirstProfileOnboardingPresentation.resolve(
            runtimeAvailability: availability,
            isCreatingProfile: false
        )

        #expect(presentation.primaryAction == .retryRuntimeCheck)
        #expect(presentation.primaryTitle == "Повторить проверку")
        #expect(presentation.primaryIsEnabled)
        #expect(!presentation.primaryTitle.contains("открыть"))
        #expect(presentation.statusMessage?.isEmpty == false)
    }

    @Test(arguments: [
        BrowserRuntimeAvailability.resolving,
        BrowserRuntimeAvailability.ready,
        BrowserRuntimeAvailability.missing,
        BrowserRuntimeAvailability.invalid(message: "Повреждён файл"),
    ])
    func creatingStateIsTerminalAndDisabled(
        availability: BrowserRuntimeAvailability
    ) {
        let presentation = FirstProfileOnboardingPresentation.resolve(
            runtimeAvailability: availability,
            isCreatingProfile: true
        )

        #expect(presentation.primaryAction == .unavailable)
        #expect(!presentation.primaryIsEnabled)
        #expect(presentation.primaryTitle == "Создаём профиль…")
    }
}
