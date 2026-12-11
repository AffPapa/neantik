import Testing
@testable import NeAntik

struct BrowserLaunchActionPresentationTests {
    @Test
    func liteProxyBlocksLaunchWithoutHidingStopOrDirectLaunch() {
        let reason = LiteWebKitProxyAvailability.blockedReason
        #expect(LiteWebKitProxyAvailability.blocks(engine: .webkit, hasProxy: true, isLite: true))
        #expect(!LiteWebKitProxyAvailability.blocks(engine: .webkit, hasProxy: false, isLite: true))
        #expect(!LiteWebKitProxyAvailability.blocks(engine: .webkit, hasProxy: true, isLite: false))
        #expect(!LiteWebKitProxyAvailability.blocks(engine: .chromium, hasProxy: true, isLite: true))
        let blocked = BrowserLaunchActionPresentation.resolve(processState: .stopped, isArchived: false,
            runtimeAvailability: .ready, routeBlockReason: reason)
        #expect(blocked.title == "Запуск заблокирован")
        #expect(blocked.help == reason && !blocked.isEnabled)
        let running = BrowserLaunchActionPresentation.resolve(processState: .managed, isArchived: false,
            runtimeAvailability: .ready, routeBlockReason: reason)
        #expect(running.title == "Остановить" && running.isEnabled)
    }

    @Test
    func qualifiedLiteHostOnlyUnlocksAnOwnedStore() {
        var profile = BrowserProfile(name: "fixture")
        profile.engine = .webkit
        profile.proxy = ProxyConfiguration(kind: .http, host: "127.0.0.1", port: 8080, username: "fixture")
        profile.webKitRuntimeGeneration = .system
        #expect(LiteWebKitProxyAvailability.blocks(profile, isLite: true, ownedHostAvailable: true))
        profile.webKitRuntimeGeneration = .isolatedV1
        #expect(!LiteWebKitProxyAvailability.blocks(profile, isLite: true, ownedHostAvailable: true))
        #expect(LiteWebKitProxyAvailability.blocks(profile, isLite: true, ownedHostAvailable: false))
    }

    @Test
    func closingKeepsEveryPrimaryActionPendingAndDisabled() {
        for archived in [false, true] {
            let presentation = BrowserLaunchActionPresentation.resolve(processState: .closing, isArchived: archived,
                runtimeAvailability: .missing, isProxyTesting: true, isLaunchPreparation: true)
            #expect(presentation.title == "Закрывается…")
            #expect(!presentation.isEnabled)
            #expect(presentation.help.contains("браузер и прокси"))
        }
        #expect(BrowserProfileProcessState.closing.isRunning)
        #expect(!BrowserProfileProcessState.closing.canRequestStop)
        #expect(BrowserProfileProcessState.closing.statusTone == .activity)
    }
    @Test
    func processStatusToneDoesNotMarkManualOrRecoveryStatesHealthy() {
        #expect(BrowserProfileProcessState.stopped.statusTone == .neutral)
        #expect(BrowserProfileProcessState.checking.statusTone == .activity)
        #expect(BrowserProfileProcessState.managed.statusTone == .healthy)
        #expect(
            BrowserProfileProcessState.externalVerified.statusTone == .healthy
        )
        #expect(
            BrowserProfileProcessState.externalManualOnly.statusTone ==
                .attention
        )
        #expect(
            BrowserProfileProcessState.externalUnverified.statusTone ==
                .attention
        )
        #expect(
            BrowserProfileProcessState.recoveryRequired.statusTone ==
                .attention
        )
    }

    @Test
    func stoppedProfileCanLaunchAfterRuntimeResolution() {
        let presentation = BrowserLaunchActionPresentation.resolve(
            processState: .stopped,
            isArchived: false,
            runtimeAvailability: .ready
        )

        #expect(presentation.title == "Запустить")
        #expect(presentation.systemImage == "play.fill")
        #expect(presentation.isEnabled)
        #expect(presentation.help == "Запустить профиль")
    }

    @Test
    func stoppedProfileCannotStartAgainWhileAnotherLaunchIsPreparing() {
        let presentation = BrowserLaunchActionPresentation.resolve(
            processState: .stopped,
            isArchived: false,
            runtimeAvailability: .ready,
            isManagerPreparing: true
        )

        #expect(presentation.title == "Подготовка запуска…")
        #expect(presentation.systemImage == "hourglass")
        #expect(!presentation.isEnabled)
        #expect(presentation.help.contains("повторно нажимать не нужно"))
    }

    @Test
    func activeProfileKeepsItsStopActionWhileAnotherLaunchIsPreparing() {
        let presentation = BrowserLaunchActionPresentation.resolve(
            processState: .managed,
            isArchived: false,
            runtimeAvailability: .ready,
            isManagerPreparing: true
        )

        #expect(presentation.title == "Остановить")
        #expect(presentation.isEnabled)
    }

    @Test
    func runtimeResolutionExplainsWhyStoppedProfileCannotLaunchYet() {
        let presentation = BrowserLaunchActionPresentation.resolve(
            processState: .stopped,
            isArchived: false,
            runtimeAvailability: .resolving
        )

        #expect(presentation.title == "Проверка…")
        #expect(presentation.systemImage == "hourglass")
        #expect(!presentation.isEnabled)
        #expect(presentation.help.contains("проверяет браузерный движок"))
        #expect(presentation.help.contains("после проверки"))
    }

    @Test
    func missingRuntimeKeepsLaunchVisibleButDisabledWithRecoveryHelp() {
        let presentation = BrowserLaunchActionPresentation.resolve(
            processState: .stopped,
            isArchived: false,
            runtimeAvailability: .missing
        )

        #expect(presentation.title == "Запустить")
        #expect(presentation.systemImage == "play.fill")
        #expect(!presentation.isEnabled)
        #expect(
            presentation.help ==
                "Встроенный браузерный движок не найден. " +
                "Переустанови NeAntik из официального DMG или ZIP."
        )
    }

    @Test
    func invalidRuntimeKeepsLaunchVisibleButExplainsSpecificFailure() {
        let presentation = BrowserLaunchActionPresentation.resolve(
            processState: .stopped,
            isArchived: false,
            runtimeAvailability: .invalid(
                message: "Подпись браузерного движка не подтверждена."
            )
        )

        #expect(presentation.title == "Запустить")
        #expect(presentation.systemImage == "play.fill")
        #expect(!presentation.isEnabled)
        #expect(
            presentation.help ==
                "Браузерный движок не готов: " +
                "Подпись браузерного движка не подтверждена."
        )
    }

    @Test
    func emptyInvalidRuntimeMessageStillHasActionableGuidance() {
        let presentation = BrowserLaunchActionPresentation.resolve(
            processState: .stopped,
            isArchived: false,
            runtimeAvailability: .invalid(message: "  \n ")
        )

        #expect(!presentation.isEnabled)
        #expect(
            presentation.help ==
                "Браузерный движок не готов. Переустанови NeAntik " +
                "из официального DMG или ZIP."
        )
    }

    @Test
    func checkingStateIsPendingAndDisabled() {
        let presentation = BrowserLaunchActionPresentation.resolve(
            processState: .checking,
            isArchived: false,
            runtimeAvailability: .ready
        )

        #expect(presentation.title == "Подготовка…")
        #expect(presentation.systemImage == "hourglass")
        #expect(!presentation.isEnabled)
        #expect(presentation.help == BrowserProfileProcessState.checking.guidance)
    }

    @Test
    func automaticPreparationHasAnImmediateCancelAction() {
        let presentation = BrowserLaunchActionPresentation.resolve(
            processState: .checking,
            isArchived: false,
            runtimeAvailability: .ready,
            isLaunchPreparation: true
        )

        #expect(presentation.title == "Отменить подготовку")
        #expect(presentation.systemImage == "xmark.circle.fill")
        #expect(presentation.isEnabled)
    }

    @Test
    func manualProxyTestIsNotPresentedAsABrowserLaunch() {
        let presentation = BrowserLaunchActionPresentation.resolve(
            processState: .stopped,
            isArchived: false,
            runtimeAvailability: .ready,
            isProxyTesting: true
        )

        #expect(presentation.title == "Проверка прокси…")
        #expect(presentation.systemImage == "hourglass")
        #expect(!presentation.isEnabled)
    }

    @Test
    func managedProfileKeepsSafeStopForEveryRuntimeAvailability() {
        let availabilities: [BrowserRuntimeAvailability] = [
            .resolving,
            .ready,
            .missing,
            .invalid(message: "Движок повреждён."),
        ]

        for availability in availabilities {
            let presentation = BrowserLaunchActionPresentation.resolve(
                processState: .managed,
                isArchived: false,
                runtimeAvailability: availability
            )

            #expect(presentation.title == "Остановить")
            #expect(presentation.systemImage == "stop.fill")
            #expect(presentation.isEnabled)
            #expect(presentation.help == "Остановить профиль")
        }
    }

    @Test
    func safeStopWinsOverStaleArchivedFlagForRunningProfile() {
        let presentation = BrowserLaunchActionPresentation.resolve(
            processState: .managed,
            isArchived: true,
            runtimeAvailability: .missing
        )

        #expect(presentation.title == "Остановить")
        #expect(presentation.systemImage == "stop.fill")
        #expect(presentation.isEnabled)
    }

    @Test
    func verifiedExternalProfileCanBeStoppedForEveryRuntimeAvailability() {
        let availabilities: [BrowserRuntimeAvailability] = [
            .resolving,
            .ready,
            .missing,
            .invalid(message: "Движок повреждён."),
        ]

        for availability in availabilities {
            let presentation = BrowserLaunchActionPresentation.resolve(
                processState: .externalVerified,
                isArchived: false,
                runtimeAvailability: availability
            )

            #expect(presentation.title == "Остановить")
            #expect(presentation.systemImage == "stop.fill")
            #expect(presentation.isEnabled)
            #expect(
                presentation.help ==
                    BrowserProfileProcessState.externalVerified.guidance
            )
        }
    }

    @Test
    func manualCloseStatesUseDisabledHandActionAndSpecificGuidance() {
        let states: [BrowserProfileProcessState] = [
            .externalManualOnly,
            .externalUnverified,
        ]

        for state in states {
            let presentation = BrowserLaunchActionPresentation.resolve(
                processState: state,
                isArchived: false,
                runtimeAvailability: .missing
            )

            #expect(presentation.title == "Закрыть вручную")
            #expect(presentation.systemImage == "hand.raised.fill")
            #expect(!presentation.isEnabled)
            #expect(presentation.help == state.guidance)
        }
    }

    @Test
    func recoveryStateDoesNotAssumeAnOpenWindowOrPromiseAutomaticRecovery() {
        let presentation = BrowserLaunchActionPresentation.resolve(
            processState: .recoveryRequired, isArchived: false, runtimeAvailability: .missing)
        #expect(presentation.title == "Требуется проверка")
        #expect(presentation.systemImage == "exclamationmark.triangle.fill")
        #expect(!presentation.isEnabled)
        #expect(presentation.help == BrowserProfileProcessState.recoveryRequired.guidance)
        #expect(presentation.help.contains("Если окно браузера открыто"))
        #expect(presentation.help.contains("состояние профиля"))
        #expect(!presentation.help.contains("разблокируется"))
        #expect(!presentation.help.contains("Данные профиля сохранены"))
    }

    @Test
    func archivedStoppedProfileCannotLaunch() {
        let presentation = BrowserLaunchActionPresentation.resolve(
            processState: .stopped,
            isArchived: true,
            runtimeAvailability: .missing
        )

        #expect(presentation.title == "В архиве")
        #expect(presentation.systemImage == "archivebox")
        #expect(!presentation.isEnabled)
        #expect(presentation.help.contains("Верни профиль из архива"))
    }

    @Test
    func archivedStateTakesPriorityOverEveryRuntimeAvailability() {
        let availabilities: [BrowserRuntimeAvailability] = [
            .resolving,
            .ready,
            .missing,
            .invalid(message: "Движок повреждён."),
        ]

        for availability in availabilities {
            let presentation = BrowserLaunchActionPresentation.resolve(
                processState: .stopped,
                isArchived: true,
                runtimeAvailability: availability
            )

            #expect(presentation.title == "В архиве")
            #expect(presentation.systemImage == "archivebox")
            #expect(!presentation.isEnabled)
        }
    }
}
