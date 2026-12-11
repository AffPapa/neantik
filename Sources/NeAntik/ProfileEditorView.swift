import AppKit
import SwiftUI

enum ProxyPasswordUpdate: Equatable {
  case keepExisting
  case replace(String)
  case delete

  static func resolve(
    currentHasUsername: Bool,
    originalHadUsername: Bool,
    enteredPassword: String,
    originalPassword: String?,
    readFailed: Bool
  ) -> Self {
    guard currentHasUsername else {
      return .delete
    }
    guard originalHadUsername else {
      return enteredPassword.isEmpty
        ? .delete
        : .replace(enteredPassword)
    }
    if readFailed {
      return enteredPassword.isEmpty
        ? .keepExisting
        : .replace(enteredPassword)
    }
    if enteredPassword == (originalPassword ?? "") {
      return .keepExisting
    }
    return enteredPassword.isEmpty
      ? .delete
      : .replace(enteredPassword)
  }
}

struct ProfileEditorEnginePresentation: Equatable, Sendable {
  let showsPicker: Bool
  let isAvailable: Bool

  static func resolve(engine: BrowserEngine, available: [BrowserEngine]) -> Self {
    let isAvailable = available.contains(engine)
    return Self(showsPicker: available.count > 1 && isAvailable, isAvailable: isAvailable)
  }
}

struct ProfileEditorFolderPresentation: Equatable, Sendable {
  static let searchablePickerThreshold = 8

  let quickOptions: [ProfileFolderCommandOption]
  let selectedTitle: String
  let offersSearchablePicker: Bool

  static func resolve(
    folders: [ProfileFolder],
    selectedFolderID: UUID?
  ) -> Self {
    let offersSearchablePicker =
      folders.count > searchablePickerThreshold
    let projection = ProfileFolderCommandProjection.resolve(
      folders: folders,
      currentFolderID: selectedFolderID,
      limit: offersSearchablePicker
        ? ProfileFolderCommandProjection.defaultLimit
        : folders.count + 1
    )
    let selectedTitle = folders.first(where: {
      $0.id == selectedFolderID
    })?.name ?? "Без папки"
    return Self(
      quickOptions: projection.options,
      selectedTitle: selectedTitle,
      offersSearchablePicker: offersSearchablePicker
    )
  }
}

struct ProfileEditorProxyContextPresentation: Equatable, Sendable {
  let title: String
  let detail: String
  let systemImage: String
  let requiresAttention: Bool

  static func resolve(
    evidence: ProxyContextEvidence,
    now: Date = Date()
  ) -> Self {
    let isFresh = evidence.isFresh(relativeTo: now)
    return Self(
      title: isFresh
        ? "Контекст прокси свежий"
        : "Контекст прокси устарел",
      detail: String(
        format: NSLocalizedString(
          isFresh
            ? "Источник: %@ · проверено %@. Перед каждым запуском профиля NeAntik проверит прокси заново."
            : "Источник: %@ · проверено %@. Перед следующим запуском профиля NeAntik проверит прокси заново.",
          comment: "Proxy context freshness details"
        ), evidence.source, evidence.observedAt.neAntikDisplayDateTime
      ),
      systemImage: isFresh
        ? "checkmark.circle.fill"
        : "exclamationmark.triangle.fill",
      requiresAttention: !isFresh
    )
  }
}

enum ProfileProxyTestPresentation {
  static func successMessage(
    location: String,
    hasCompleteRouteContext: Bool = true,
    engine: BrowserEngine
  ) -> String {
    let cleanLocation = location.trimmingCharacters(in: .whitespacesAndNewlines)
    if engine == .webkit {
      let observation = cleanLocation.isEmpty
        ? NSLocalizedString("Прокси ответил на предварительную проверку curl.", comment: "WebKit proxy check result")
        : String(format: NSLocalizedString("Местоположение по проверке curl — %@.", comment: "WebKit proxy check location"), cleanLocation)
      return observation + NSLocalizedString(" WebKit использует язык и часовой пояс macOS. Маршрут окна проверяется отдельно.", comment: "WebKit route verification notice")
    }
    guard hasCompleteRouteContext else {
      return NSLocalizedString("Прокси отвечает, но часовой пояс и язык не определены. Повтори проверку перед запуском.", comment: "Incomplete proxy context")
    }
    return cleanLocation.isEmpty
      ? NSLocalizedString("Проверка через прокси прошла", comment: "Proxy check result")
      : String(format: NSLocalizedString("Проверка через прокси прошла · %@", comment: "Proxy check result and location"), cleanLocation)
  }
}

private enum ProxyEntryMode: String, CaseIterable {
  case paste = "Вставить строку"
  case manual = "Поля"
}

/// Value comparison prevents both lost paste drafts and stale dirty flags
/// after reverting an edit. Secrets remain transient and are never logged.
struct ProfileEditorDraft: Equatable {
  let values: [String]
  let tags: [String]
  let folderID: UUID?
}

struct ProfileEditorView: View {
  let original: BrowserProfile?
  let keychain: KeychainStore
  let paths: AppPaths
  let folders: [ProfileFolder]
  let suggestedTags: [String]
  let onSave: (
    BrowserProfile,
    ProxyPasswordUpdate,
    UUID?
  ) throws -> Void
  private let onClose: (() -> Void)?
  private let originalProxyPassword: String?
  private let proxyPasswordReadFailed: Bool
  @State private var draftProfileID: UUID
  private let initialFocus: ProfileEditorField?
  private let supportsSystemFontPolicy: Bool
  // SwiftUI rebuilds this view value while retaining its edited state. Keep
  // the original snapshot and ID in the same storage lifetime as those fields.
  @State private var initialDraft: ProfileEditorDraft

  @Environment(\.dismiss) private var dismiss
  @State private var showingCustomProxyDiagnostic = false
  @State private var name: String
  @State private var quickStartTemplate: ProfileQuickStartTemplate = .blank
  @State private var generatedTemplateName: String?
  @State private var generatedTemplateTag: String?
  @State private var colorHex: String
  @State private var symbolName: String
  @State private var tags: [String]
  @State private var note: String
  @State private var showsNoteEditor: Bool
  @State private var selectedFolderID: UUID?
  @State private var startURL: String
  @State private var engine: BrowserEngine
  @State private var fontPolicy: BrowserFontPolicy
  @State private var privacyPolicy: BrowserPrivacyPolicy
  @State private var webKitMediaPolicy: WebKitMediaPolicy
  @State private var webKitBlockPeerConnections: Bool
  @State private var webKitRelayOnly: Bool
  @State private var startupMode: BrowserStartupMode
  @State private var usesProxy: Bool
  @State private var proxyKind: ProxyKind
  @State private var proxyHost: String
  @State private var proxyPort: String
  @State private var proxyUsername: String
  @State private var proxyPassword: String
  @State private var proxyImportText = ""
  @State private var proxyEntryMode: ProxyEntryMode
  @State private var proxyImportOrder: ProxyImportOrder = .automatic
  @State private var proxyImportMessage: String?
  @State private var proxyImportFailed = false
  @State private var isApplyingProxyImport = false
  @State private var detectedProxy: ProxyConfiguration?
  @State private var detectedTimezone: String?
  @State private var detectedLocale: String?
  @State private var detectedLocation: String?
  @State private var detectedProxyContextEvidence: ProxyContextEvidence?
  @State private var errorMessage: String?
  @State private var validationIssue: ProfileEditorValidationIssue?
  @State private var testMessage: String?
  @State private var proxyTestSucceeded = false
  @State private var isTesting = false
  @State private var proxyTestTask: Task<Void, Never>?
  @State private var protocolDetectionTask: Task<Void, Never>?
  @State private var protocolDiscovery = ProxyProtocolDiscovery()
  @State private var protocolDetectionError: String?
  private var isDetectingProtocol: Bool { protocolDetectionTask != nil }
  @State private var showsAdvancedOptions = false
  private var hasUnsavedChanges: Bool {
    initialDraft != ProfileEditorDraft(values: [name, colorHex, symbolName, note, startURL, startupMode.rawValue, engine.rawValue, webKitMediaPolicy.rawValue, String(webKitBlockPeerConnections), String(webKitRelayOnly), fontPolicy.rawValue, privacyPolicy.draftToken,
      String(usesProxy), proxyKind.rawValue, proxyHost, proxyPort, proxyUsername,
      proxyPassword, proxyImportText], tags: tags, folderID: selectedFolderID)
  }
  @State private var showingDiscardConfirmation = false
  @State private var showingFolderPicker = false
  @FocusState private var focusedField: ProfileEditorField?
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  init(
    original: BrowserProfile?,
    creationTemplate: UserProfileTemplate? = nil,
    keychain: KeychainStore,
    folders: [ProfileFolder],
    initialFolderID: UUID?,
    suggestedTags: [String],
    paths: AppPaths = AppPaths(),
    showsAdvancedOptionsInitially: Bool = false,
    initialFocus: ProfileEditorField? = nil,
    supportsSystemFontPolicy: Bool = false,
    onClose: (() -> Void)? = nil,
    onSave: @escaping (
      BrowserProfile,
      ProxyPasswordUpdate,
      UUID?
    ) throws -> Void
  ) {
    self.original = original
    self.keychain = keychain
    self.paths = paths
    self.folders = folders.sorted(by: ProfileFolder.areInIncreasingOrder)
    self.suggestedTags = suggestedTags
    self.onSave = onSave
    self.onClose = onClose
    self.initialFocus = initialFocus
    self.supportsSystemFontPolicy = supportsSystemFontPolicy
    _showsAdvancedOptions = State(
      initialValue: showsAdvancedOptionsInitially
    )

    var profile = original ?? creationTemplate?.makeProfile() ?? BrowserProfile(
      name: "",
      fontPolicy: .defaultForCreation(supportsSystemFontPolicy: supportsSystemFontPolicy),
      privacyPolicy: .balanced
    )
    if original == nil, NeAntikApplicationEnvironment.runsWithoutBundledChromium {
      profile.engine = .webkit
      profile.fontPolicy = .native
      profile.privacyPolicy = .legacy
    }
    #if NEANTIK_CHROMIUM_ONLY
    // A retained WebKit template may still be useful as a source of ordinary
    // profile metadata, but this build creates Chromium profiles only.
    if original == nil, profile.engine == .webkit {
      profile.engine = .chromium
      profile.webKitRuntimeGeneration = .system
      profile.webKitMediaPolicy = .ask
      profile.webKitBlockPeerConnections = false
      profile.webKitRelayOnly = false
    }
    #endif
    _draftProfileID = State(initialValue: profile.id)
    _name = State(initialValue: profile.name)
    _colorHex = State(initialValue: profile.colorHex)
    _symbolName = State(initialValue: profile.displaySymbolName)
    _tags = State(initialValue: profile.tags)
    _note = State(initialValue: profile.note)
    _showsNoteEditor = State(initialValue: initialFocus == .note)
    _selectedFolderID = State(
      initialValue: folders.contains { $0.id == initialFolderID }
        ? initialFolderID
        : nil
    )
    _startURL = State(initialValue: profile.startURL)
    _engine = State(initialValue: profile.engine)
    _fontPolicy = State(initialValue: profile.fontPolicy)
    _privacyPolicy = State(initialValue: profile.privacyPolicy)
    _webKitMediaPolicy = State(initialValue: profile.webKitMediaPolicy)
    _webKitBlockPeerConnections = State(initialValue: profile.webKitBlockPeerConnections)
    _webKitRelayOnly = State(initialValue: profile.webKitRelayOnly)
    _startupMode = State(initialValue: profile.startupMode)
    _usesProxy = State(initialValue: profile.proxy != nil)
    _proxyKind = State(initialValue: profile.proxy?.kind ?? .http)
    _proxyHost = State(initialValue: profile.proxy?.host ?? "")
    _proxyEntryMode = State(initialValue: profile.proxy == nil ? .paste : .manual)
    _proxyPort = State(initialValue: profile.proxy.map { String($0.port) } ?? "")
    _proxyUsername = State(initialValue: profile.proxy?.username ?? "")
    if original == nil {
      originalProxyPassword = nil
      proxyPasswordReadFailed = false
      _proxyPassword = State(initialValue: "")
    } else {
      do {
        let password = try keychain.configuredProxyPassword(for: profile)
        originalProxyPassword = password
        proxyPasswordReadFailed = false
        _proxyPassword = State(
          initialValue: password ?? ""
        )
      } catch {
        originalProxyPassword = nil
        proxyPasswordReadFailed = true
        _proxyPassword = State(initialValue: "")
        _errorMessage = State(
          initialValue:
            "Не удалось прочитать пароль прокси: \(error.localizedDescription)"
        )
      }
    }
    _initialDraft = State(initialValue: ProfileEditorDraft(values: [profile.name, profile.colorHex, profile.displaySymbolName,
      profile.note, profile.startURL, profile.startupMode.rawValue, profile.engine.rawValue, profile.webKitMediaPolicy.rawValue, String(profile.webKitBlockPeerConnections), String(profile.webKitRelayOnly), profile.fontPolicy.rawValue, profile.privacyPolicy.draftToken, String(profile.proxy != nil), (profile.proxy?.kind ?? .http).rawValue,
      profile.proxy?.host ?? "", profile.proxy.map { String($0.port) } ?? "",
      profile.proxy?.username ?? "", originalProxyPassword ?? "", ""], tags: profile.tags,
      folderID: folders.contains { $0.id == initialFolderID } ? initialFolderID : nil))
    _detectedProxy = State(
      initialValue: profile.identity.timezoneIdentifier == nil
        ? nil
        : profile.proxy
    )
    _detectedTimezone = State(
      initialValue: profile.identity.timezoneIdentifier
    )
    _detectedLocale = State(
      initialValue: profile.identity.localeIdentifier
    )
    _detectedLocation = State(initialValue: nil)
    _detectedProxyContextEvidence = State(
      initialValue: profile.identity.proxyContextEvidence
    )
  }

  init(
    original: BrowserProfile?,
    keychain: KeychainStore,
    showsAdvancedOptionsInitially: Bool = false,
    onSave: @escaping (BrowserProfile, ProxyPasswordUpdate) throws -> Void
  ) {
    self.init(
      original: original,
      keychain: keychain,
      folders: [],
      initialFolderID: nil,
      suggestedTags: original?.tags ?? [],
      showsAdvancedOptionsInitially: showsAdvancedOptionsInitially
    ) { profile, passwordUpdate, _ in
      try onSave(profile, passwordUpdate)
    }
  }

  private var privacyPolicySection: some View {
    Section("Защита профиля") {
      Picker("Режим защиты", selection: Binding(
        get: { privacyPolicy.presetName },
        set: { if let value = privacyPolicy.applyingPreset($0) { privacyPolicy = value; if $0 != "legacy" { fontPolicy = .systemV1 } } }
      )) {
        Text("Прежние настройки").tag("legacy")
        Text("Сбалансированный").tag("balanced")
        Text("Строгий").tag("strict")
        if privacyPolicy.presetName == "custom" { Text("Свои настройки").tag("custom") }
      }
      Text("Сбалансированный режим ограничивает локальную сеть и трекеры. Строгий также запрещает WebRTC, камеру, микрофон, геолокацию и уведомления и выравнивает размер области страницы. Совместимость сайтов может измениться.")
        .font(.caption).foregroundStyle(.secondary)
      if privacyPolicy.restrictsUserExtensions {
        Text("В строгом режиме и при своих настройках обычные расширения профиля отключаются; их данные сохраняются.")
          .font(.caption).foregroundStyle(.secondary)
      }
      Text("Политика применяется только совместимым движком; при отсутствии поддержки запуск отклоняется без частичного применения настроек.")
        .font(.caption).foregroundStyle(.secondary)
      if privacyPolicy != .legacy {
        Picker("WebRTC", selection: $privacyPolicy.rtc) {
          Text("Выключен").tag(BrowserPrivacyPolicy.RTC.off)
          Text("Ограничить прямой UDP").tag(BrowserPrivacyPolicy.RTC.proxyOnly)
          if privacyPolicy.rtc == .automatic { Text("Прежняя политика").tag(BrowserPrivacyPolicy.RTC.automatic) }
        }
        Text("Режим «Ограничить прямой UDP» без прокси выключает WebRTC. С прокси он ограничивает прямой UDP; работа звонков через TURN зависит от сайта и не подтверждена проверкой маршрута.")
          .font(.caption).foregroundStyle(.secondary)
      }
      if privacyPolicy.siteProtection {
        DisclosureGroup("Совместимость ссылок") {
          Toggle("Очищать известные метки в адресах", isOn: $privacyPolicy.trackingParameterCleanup)
          Text("Некоторые подписанные ссылки могут перестать работать после очистки. Отключение также может ослабить защиту от отслеживания через перенаправления.")
            .font(.caption).foregroundStyle(.secondary)
        }
      }
      if original == nil {
        Toggle("Очищать данные сайтов после закрытия", isOn: Binding(
          get: { privacyPolicy.retention == .ephemeral },
          set: { privacyPolicy.retention = $0 ? .ephemeral : .persistent }
        ))
      } else {
        LabeledContent("Хранение данных", value: privacyPolicy.retention == .ephemeral ? "Одноразовый сеанс" : "Постоянное")
      }
      if privacyPolicy.retention == .ephemeral {
        Text("Каждый запуск начинает новый сеанс. Настройки профиля, скачанные файлы и экспорт сохраняются. Физическое стирание данных с SSD не гарантируется. Режим хранения существующего профиля менять нельзя.")
          .font(.caption).foregroundStyle(.secondary)
      }
    }
  }

  var body: some View {
    VStack(spacing: 0) {
      HStack {
        Text(verbatim: NSLocalizedString(original == nil ? "Создать профиль" : "Настройки профиля", comment: "Profile editor heading"))
          .font(.title3.weight(.semibold))
          .accessibilityHeading(.h1)
        Spacer()
        HelpLink(topic: .profiles)
      }
      .padding(.horizontal, 20)
      .padding(.top, 16)
      .padding(.bottom, 8)

      if let errorMessage {
        Label(errorMessage, systemImage: "exclamationmark.circle.fill")
          .font(.callout)
          .foregroundStyle(.red)
          .frame(maxWidth: .infinity, alignment: .leading)
          .padding(.horizontal, 20)
          .padding(.bottom, 8)
      }

      ScrollViewReader { scrollProxy in
        Form {
        if original == nil {
          Section("Быстрый старт") {
            Picker("Шаблон", selection: $quickStartTemplate) {
              ForEach(ProfileQuickStartTemplate.allCases) { template in
                Text(verbatim: NSLocalizedString(template.title, comment: "Quick-start template")).tag(template)
              }
            }
            .accessibilityLabel("Шаблон нового профиля")
            .onChange(of: quickStartTemplate) { previous, template in
              let replacingGeneratedName = generatedTemplateName == name
              let templateNameWasAlreadyPresent =
                template.suggestedName == name
              let templateTagWasAlreadyPresent = template.suggestedTag.map {
                suggestedTag in tags.contains(where: {
                  $0.localizedCaseInsensitiveCompare(suggestedTag) == .orderedSame
                })
              } ?? true
              let replacingGeneratedTag = previous.suggestedTag.map { tag in
                generatedTemplateTag == tag && tags.contains(where: {
                  $0.localizedCaseInsensitiveCompare(tag) == .orderedSame
                })
              } ?? false
              let draft = template.draft(
                name: name,
                tags: tags,
                replacing: previous,
                replacingGeneratedName: replacingGeneratedName,
                replacingGeneratedTag: replacingGeneratedTag
              )
              let changed = draft.name != name || draft.tags != tags
              generatedTemplateName =
                changed && !templateNameWasAlreadyPresent &&
                    draft.name == template.suggestedName
                  ? template.suggestedName
                  : nil
              generatedTemplateTag =
                changed && !templateTagWasAlreadyPresent &&
                    template.suggestedTag.map({ tag in
                  draft.tags.contains(where: {
                    $0.localizedCaseInsensitiveCompare(tag) == .orderedSame
                  })
                }) == true
                  ? template.suggestedTag
                  : nil
              name = draft.name
              tags = draft.tags
            }
            Text("Заполняются только название и тег. Остальные параметры можно изменить перед сохранением.")
              .font(.caption)
              .foregroundStyle(.secondary)
          }
        }
        Section("Профиль") {
          let available = NeAntikApplicationEnvironment.runsWithoutBundledChromium
            ? [.webkit] : BrowserEngine.allCases
          let enginePresentation = ProfileEditorEnginePresentation.resolve(
            engine: engine, available: available
          )
          if enginePresentation.showsPicker {
            Picker("Движок браузера", selection: $engine) {
              ForEach(available) { Text(verbatim: NSLocalizedString($0.title, comment: "Profile option")).tag($0) }
            }
            .pickerStyle(.segmented)
            .disabled(original != nil)
            .onChange(of: engine) { _, value in
              if value == .webkit { fontPolicy = .native }
            }
          } else {
            LabeledContent("Движок браузера", value: NSLocalizedString(engine.title, comment: "Profile engine"))
          }
          if enginePresentation.isAvailable {
            Text(verbatim: NSLocalizedString(engine.settingsSummary, comment: "Browser engine description") + (engine == .webkit && !WebKitMediaFeature.isEnabled ? NSLocalizedString(" Камера и микрофон пока отключены.", comment: "WebKit media notice") : ""))
              .font(.callout).foregroundStyle(.secondary)
          } else {
            Text("Этот движок недоступен в текущем выпуске. Данные профиля сохранены.")
              .font(.callout).foregroundStyle(.secondary)
          }
          if original != nil && enginePresentation.showsPicker {
            Text("Чтобы выбрать другой движок, создай новый профиль.")
              .font(.callout).foregroundStyle(.secondary)
          }

          TextField("Название", text: $name)
            .accessibilityLabel("Название профиля")
            .focused($focusedField, equals: .name)
            .id(ProfileEditorField.name)
            .onSubmit {
              focusedField = nil
            }
            .onChange(of: name) { _, value in
              if value != generatedTemplateName {
                generatedTemplateName = nil
              }
              clearValidation(for: .name)
              if value.count > BrowserProfile.maximumNameLength {
                name = String(
                  value.prefix(
                    BrowserProfile.maximumNameLength
                  )
                )
              }
            }
          Text(verbatim: String(format: NSLocalizedString("%ld из %ld символов", comment: "Character count"), name.count, BrowserProfile.maximumNameLength))
          .font(.caption)
          .foregroundStyle(.secondary)
          validationLabel(for: .name)
        }

        if engine == .webkit {
          Section("WebRTC") {
            if usesProxy && (WebKitPeerConnectionPolicy.productionRelayEnabled() || webKitRelayOnly) {
              Toggle("Разрешить соединения WebRTC только через TURN", isOn: Binding(
                get: { webKitRelayOnly },
                set: { active in
                  webKitRelayOnly = active
                  if active { webKitBlockPeerConnections = false }
                }
              ))
              .disabled(!WebKitPeerConnectionPolicy.productionRelayEnabled() && !webKitRelayOnly)
              Text("Без этой настройки WebKit блокирует peer-соединения в прокси-профиле.")
                .font(.callout).foregroundStyle(.secondary)
            } else if usesProxy {
              Text("WebKit блокирует peer-соединения в прокси-профиле.")
                .font(.callout).foregroundStyle(.secondary)
            } else {
              Toggle("Отключать peer-соединения WebRTC", isOn: $webKitBlockPeerConnections)
            }
          }
        }
        if engine == .webkit && WebKitMediaFeature.isEnabled {
          Section("Камера и микрофон") {
            Picker("Доступ сайтов", selection: $webKitMediaPolicy) {
              ForEach(WebKitMediaPolicy.allCases) { Text(verbatim: NSLocalizedString($0.title, comment: "Profile option")).tag($0) }
            }
            Text("«Спрашивать» оставляет запрос доступа WebKit и macOS. «Запретить» отклоняет запросы всех сайтов этого профиля. Измени настройку после остановки профиля. Это не отключает сетевые соединения WebRTC.")
              .font(.callout).foregroundStyle(.secondary)
          }
        }
        if engine == .chromium {
        Section("Шрифты") {
          Toggle("Только системные шрифты Mac", isOn: Binding(
            get: { fontPolicy == .systemV1 },
            set: { fontPolicy = $0 ? .systemV1 : .native }
          ))
          .disabled(!supportsSystemFontPolicy && fontPolicy == .native)
          Text("Ограничивает доступ сайтов к установленным шрифтам; системный набор зависит от macOS. Шрифты сайта продолжают работать. Cookies и данные сайтов сохраняются.")
            .font(.callout).foregroundStyle(.secondary)
          if !supportsSystemFontPolicy {
            Text(fontPolicy == .systemV1
              ? "Настройка сохранена, но этому движку не хватает проверенной поддержки. Обнови приложение или выключи настройку перед запуском."
              : "Для включения нужен встроенный Chromium с проверенной поддержкой этой настройки.")
              .font(.callout).foregroundStyle(.secondary)
          }
        }
        }
        Section("Сеть") {
          if !NeAntikApplicationEnvironment.runsWithoutBundledChromium || usesProxy || LiteWebKitProxyAvailability.qualifiedLiteHostAvailable {
            HelpLink(topic: .proxy)
          }
          if engine == .webkit && (!NeAntikApplicationEnvironment.runsWithoutBundledChromium || usesProxy || LiteWebKitProxyAvailability.qualifiedLiteHostAvailable) {
            Text(LiteWebKitProxyAvailability.editorProxyAvailable
              ? "С прокси новый профиль использует изолированный WebKit и своё хранилище сайтов. Без прокси — системный WebKit. Для смены режима у сохранённого профиля создай новый: данные старого сохранятся. Предварительная проверка не подтверждает маршрут окна."
              : "Настройки прокси сохраняются в профиле, но эта сборка пока не запускает WebKit с прокси. Прямое подключение вместо него не используется.")
              .font(.callout).foregroundStyle(.secondary)
          }
          if !NeAntikApplicationEnvironment.runsWithoutBundledChromium || usesProxy || LiteWebKitProxyAvailability.qualifiedLiteHostAvailable {
            Toggle("Использовать прокси", isOn: $usesProxy)
          }
          if !usesProxy {
            Text(verbatim: NSLocalizedString(FirstProfileBootstrap.directPrivacyNotice, comment: "Direct connection privacy notice"))
              .font(.caption).foregroundStyle(.secondary)
          }
          if usesProxy {
            let canProbeProxy = !LiteWebKitProxyAvailability.blocks(
              engine: engine, hasProxy: usesProxy, isLite: NeAntikApplicationEnvironment.runsWithoutBundledChromium)
            if canProbeProxy {
              Text("Проверка обращается к внешним сервисам через прокси; им виден выходной IP прокси.")
                .font(.caption).foregroundStyle(.secondary)
            }
            Text("Прокси разрешает адреса сайтов и может иметь доступ к своей локальной сети. Выбирайте доверенного провайдера.")
              .font(.caption).foregroundStyle(.secondary)
            if engine == .chromium {
              Text("Если хост прокси задан доменным именем, системный DNS может разрешать адрес самого прокси. Это описание настройки, а не измерение DNS-маршрута.")
                .font(.caption).foregroundStyle(.secondary)
            }
            Picker("Ввод прокси", selection: $proxyEntryMode) {
              ForEach(ProxyEntryMode.allCases, id: \.self) { mode in
                Text(mode.rawValue).tag(mode)
              }
            }
            .pickerStyle(.segmented)
            .help("Вставь одну строку или заполни поля вручную")
            Picker("Тип", selection: $proxyKind) {
              ForEach(ProxyKind.allCases) { kind in
                Text(verbatim: NSLocalizedString(kind.title, comment: "Proxy type")).tag(kind)
              }
            }
            Text(
              "Выбери протокол и его порт из кабинета провайдера. Порты HTTP и SOCKS5 могут различаться."
            )
            .font(.caption)
            .foregroundStyle(.secondary)

            if canProbeProxy { proxyProtocolControls }

            if proxyEntryMode == .paste {
            SecureField(
              "login:password@host:port",
              text: $proxyImportText
            )
            .accessibilityLabel("Строка прокси для импорта")
            Text(
              "login:password@host:port · без схемы используется выбранный тип"
            )
            .font(.caption)
            .foregroundStyle(.secondary)

            DisclosureGroup("Форматы и выбор протокола") {
              Text(
                "Принимаются login:password@host:port, host:port@login:password, host:port и ссылки с http://, https:// или socks5://. Схема в строке задаёт тип. HTTP-прокси подходит для HTTPS-сайтов; HTTPS-прокси означает шифрование соединения до самого прокси."
              )
              .font(.caption)
              .foregroundStyle(.secondary)
            }

            ViewThatFits(in: .horizontal) {
              HStack {
                importProxyButton
                pasteProxyButton
              }
              VStack(alignment: .leading, spacing: 8) {
                importProxyButton
                pasteProxyButton
              }
            }
            DisclosureGroup("Другой порядок полей") {
              proxyImportOrderPicker
            }
            } else {

            ViewThatFits(in: .horizontal) {
              HStack {
                TextField("Хост", text: $proxyHost)
                  .focused($focusedField, equals: .proxyHost)
                  .id(ProfileEditorField.proxyHost)
                TextField("Порт", text: $proxyPort)
                  .frame(width: 90)
                  .focused($focusedField, equals: .proxyPort)
                  .id(ProfileEditorField.proxyPort)
              }
              VStack(alignment: .leading, spacing: 8) {
                TextField("Хост", text: $proxyHost)
                  .focused($focusedField, equals: .proxyHost)
                  .id(ProfileEditorField.proxyHost)
                TextField("Порт", text: $proxyPort)
                  .focused($focusedField, equals: .proxyPort)
                  .id(ProfileEditorField.proxyPort)
              }
            }
            validationLabel(for: .proxyHost)
            validationLabel(for: .proxyPort)
            if proxyKind == .socks5 {
              Text("DNS сайтов передаётся SOCKS5-прокси. Для авторизации используются логин и пароль из Связки ключей.")
                .font(.caption).foregroundStyle(.secondary)
            }
            TextField(
                "Логин (необязательно)",
                text: $proxyUsername
              )
              SecureField(
                "Пароль (хранится в Связке ключей)",
                text: $proxyPassword
              )
              .focused($focusedField, equals: .proxyPassword)
              .id(ProfileEditorField.proxyPassword)
              validationLabel(for: .proxyPassword)
            }

            if let proxyImportMessage {
              Text(verbatim: NSLocalizedString(proxyImportMessage, comment: "Proxy import status"))
                .font(.caption)
                .foregroundColor(proxyImportFailed ? .red : .secondary)
                .accessibilityLabel(NSLocalizedString(proxyImportMessage, comment: "Proxy import status"))
            }

            if canProbeProxy {
              VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 10) {
                  if isTesting {
                    ProgressView()
                      .controlSize(.small)
                      .accessibilityHidden(true)
                    Text("Проверяем прокси…")
                      .foregroundStyle(.secondary)
                    Button("Отменить") {
                      cancelProxyTest()
                    }
                    .help("Отменить проверку прокси")
                  } else {
                    Button {
                      testProxy()
                    } label: {
                      Label(NSLocalizedString(engine == .webkit ? "Предварительно проверить прокси" : "Проверить прокси", comment: "Proxy check action"), systemImage: "network")
                    }
                    .disabled(proxyEntryMode == .paste && proxyImportText.isEmpty)
                    .disabled(isDetectingProtocol)
                    .help(engine == .webkit
                      ? "Проверка через curl; она не доказывает маршрут окна WebKit"
                      : "Разобрать введённую строку при необходимости и проверить прокси")
                    Button("Свой адрес диагностики…") {
                      if proxyEntryMode == .paste, !importProxy(source: proxyImportText) { return }
                      showingCustomProxyDiagnostic = true
                    }
                    .disabled(proxyEntryMode == .paste && proxyImportText.isEmpty)
                    .disabled(isDetectingProtocol)
                    .help("Отдельная ручная проверка через твой HTTPS-сервис; не меняет геоконтекст")
                  }
                }
                if let testMessage {
                  Text(verbatim: NSLocalizedString(testMessage, comment: "Proxy check status"))
                    .font(.caption)
                    .foregroundStyle(
                      proxyTestSucceeded ? Color.green : Color.red
                    )
                    .accessibilityLabel(NSLocalizedString(testMessage, comment: "Proxy check status"))
                }
              }

              DisclosureGroup("Как работает проверка") {
                Text(verbatim: NSLocalizedString(engine == .webkit
                  ? (LiteWebKitProxyAvailability.editorProxyAvailable
                    ? "Эта предварительная проверка использует curl и IP-сервисы. Она не измеряет маршрут окна WebKit; фактический маршрут и отказ без прямого подключения проверяются отдельно."
                    : "Эта предварительная проверка использует curl и IP-сервисы. Она не измеряет маршрут окна WebKit; в этой сборке запуск WebKit с прокси отключён.")
                  : "Проверка через прокси сверяет ответы ipwho.is и free.freeipapi.com по выходному IP, стране и часовому поясу. При недоступности используется резервный ipapi.co. Сервисы получают IP выхода прокси и данные запроса. Проверка повторяется перед запуском; маршрут Chromium проверяется отдельно.", comment: "Proxy check explanation"))
                .font(.caption)
                .foregroundStyle(.secondary)
                if !proxyUsername.isEmpty {
                  Text(verbatim: NSLocalizedString(engine == .webkit
                    ? "Логин и пароль берутся из Связки ключей для выбранного прокси. Если конфигурация не может быть применена, окно должно завершиться ошибкой без прямого маршрута."
                    : "HTTP, HTTPS и SOCKS5 используют сохранённые данные автоматически через локальный relay. Для HTTPS-прокси сначала проверяется сертификат сервера; ошибки TLS не приводят к переходу на HTTP или прямое подключение.", comment: "Proxy credential explanation"))
                  .font(.caption)
                  .foregroundStyle(.secondary)
                }
              }

            }

            if engine == .chromium, let detectedTimezone {
              Text(
                [
                  detectedLocation,
                  detectedTimezone,
                  detectedLocale,
                ]
                .compactMap { $0 }
                .joined(separator: " · ")
              )
              .font(.caption)
              .foregroundStyle(.secondary)
            }
            if engine == .chromium, let evidence = detectedProxyContextEvidence {
              let status = ProfileEditorProxyContextPresentation.resolve(
                evidence: evidence
              )
              Label(NSLocalizedString(status.title, comment: "Proxy check status"), systemImage: status.systemImage)
                .font(.caption.weight(.semibold))
                .foregroundStyle(
                  status.requiresAttention
                    ? Color.orange
                    : Color.secondary
                )
              Text(verbatim: NSLocalizedString(status.detail, comment: "Proxy check details"))
              .font(.caption)
              .foregroundStyle(.secondary)
              .accessibilityElement(children: .combine)
              .accessibilityLabel(NSLocalizedString(status.title, comment: "Proxy check status") + ". " + NSLocalizedString(status.detail, comment: "Proxy check details"))
            } else if engine == .chromium, detectedTimezone != nil {
              Label(
                "Контекст прокси без даты проверки",
                systemImage: "exclamationmark.triangle.fill"
              )
              .font(.caption.weight(.semibold))
              .foregroundStyle(.orange)
            }
          }
        }
        if engine == .chromium { privacyPolicySection }
        if showsAdvancedOptions {
        Section("Организация и заметки") {
          folderControl

          ProfileTagEditor(
            tags: $tags,
            suggestions: suggestedTags
          )
          .id(ProfileEditorField.tags)
          .onChange(of: tags) { _, value in
            if let generatedTemplateTag,
               !value.contains(where: {
                 $0.localizedCaseInsensitiveCompare(generatedTemplateTag) == .orderedSame
               })
            {
              self.generatedTemplateTag = nil
            }
          }
          validationLabel(for: .tags)

          noteEditor
        }
        }

        Section {
          Button {
            focusedField = nil
            if reduceMotion {
              showsAdvancedOptions.toggle()
            } else {
              withAnimation(.easeInOut(duration: 0.18)) {
                showsAdvancedOptions.toggle()
              }
            }
          } label: {
            HStack {
              Image(
                systemName:
                  showsAdvancedOptions
                    ? "chevron.down"
                    : "chevron.right"
              )
              .font(.caption.weight(.semibold))
              .accessibilityHidden(true)
              VStack(alignment: .leading, spacing: 2) {
                Text("Запуск и оформление")
                  .fontWeight(.semibold)
                if !showsAdvancedOptions {
                  Text("Папка, теги, заметка, стартовая страница, значок и цвет")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }
              }
              Spacer()
            }
            .frame(
              maxWidth: .infinity,
              minHeight: 28,
              alignment: .leading
            )
            .contentShape(Rectangle())
          }
          .buttonStyle(.plain)
          .accessibilityLabel("Запуск и оформление профиля")
          .accessibilityValue(
            showsAdvancedOptions ? "Развёрнуто" : "Свёрнуто"
          )
          .accessibilityHint(
            showsAdvancedOptions
              ? "Скрывает дополнительные настройки профиля"
              : "Показывает дополнительные настройки профиля"
          )

          if showsAdvancedOptions {
            Picker("При запуске", selection: $startupMode) {
              ForEach(BrowserStartupMode.allCases, id: \.self) { mode in
                Text(verbatim: NSLocalizedString(mode.title, comment: "Startup mode")).tag(mode)
              }
            }
            .accessibilityLabel("При запуске профиля")
            TextField("Стартовая страница", text: $startURL)
              .accessibilityLabel("Стартовая страница")
              .focused($focusedField, equals: .startURL)
              .id(ProfileEditorField.startURL)
            Text(verbatim: NSLocalizedString(startupMode == .restoreSession
              ? (engine == .webkit
                  ? "Адреса, порядок и выбранная вкладка сохраняются автоматически и при закрытии. После сбоя восстанавливается последний успешно сохранённый список; формы не восстанавливаются. Полные адреса остаются в приватной папке на этом Mac и не попадают в MCP или экспорт настроек. При первом запуске откроется стартовая страница."
                  : "При первом запуске откроется этот адрес, затем — сохранённые вкладки. Вкладки сохраняются после штатного закрытия браузера.")
              : "По умолчанию открывается приватная пустая страница about:blank без внешних запросов страницы. Указанный веб-адрес будет открываться при каждом запуске; сайт получит обычные данные соединения.", comment: "Profile startup description"))
              .font(.callout)
              .foregroundStyle(.secondary)
            validationLabel(for: .startURL)

            Text("Иконка")
              .font(.headline)
            LazyVGrid(
              columns: [
                GridItem(
                  .adaptive(minimum: 42, maximum: 46),
                  spacing: 10
                )
              ],
              alignment: .leading,
              spacing: 10
            ) {
              ForEach(ProfileAppearance.symbols, id: \.self) { symbol in
                Button {
                  symbolName = symbol
                } label: {
                  RoundedRectangle(cornerRadius: 10)
                    .fill(
                      symbolName == symbol
                        ? Color.accentColor
                        : Color.secondary.opacity(0.12)
                    )
                    .frame(width: 42, height: 42)
                    .overlay {
                      Image(systemName: symbol)
                        .font(
                          .system(
                            size: 18,
                            weight: .medium
                          )
                        )
                        .foregroundStyle(
                          symbolName == symbol
                            ? Color.white
                            : Color.primary
                        )
                    }
                }
                .buttonStyle(.plain)
                .accessibilityLabel(
                  String(format: NSLocalizedString("Иконка %@", comment: "Profile icon accessibility"), NSLocalizedString(ProfileAppearance.title(for: symbol), comment: "Profile icon name"))
                )
                .accessibilityValue(
                  NSLocalizedString(symbolName == symbol ? "Выбрана" : "Не выбрана", comment: "Icon selection state")
                )
              }
            }

            Text("Цвет")
              .font(.headline)
            LazyVGrid(
              columns: [
                GridItem(
                  .adaptive(minimum: 28, maximum: 32),
                  spacing: 9
                )
              ],
              alignment: .leading,
              spacing: 9
            ) {
              ForEach(ProfileAppearance.colors, id: \.self) { hex in
                Button {
                  colorHex = hex
                } label: {
                  Circle()
                    .fill(Color(hex: hex))
                    .frame(width: 24, height: 24)
                    .overlay {
                      if colorHex == hex {
                        Image(systemName: "checkmark")
                          .font(
                            .system(
                              size: 9,
                              weight: .bold
                            )
                          )
                          .foregroundStyle(
                            ProfileAppearance
                              .usesDarkForeground(for: hex)
                              ? Color.black
                              : Color.white
                          )
                      }
                    }
                    .frame(width: 32, height: 32)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(
                  NSLocalizedString(ProfileAppearance.title(forColor: hex), comment: "Profile color name")
                )
                .accessibilityValue(
                  NSLocalizedString(colorHex == hex ? "Выбран" : "Не выбран", comment: "Color selection state")
                )
              }
            }

          }
        }


        }
        .formStyle(.grouped)
        .onChange(of: validationIssue?.field) { _, field in
          guard let field else { return }
          if reduceMotion {
            scrollProxy.scrollTo(field, anchor: .center)
          } else {
            withAnimation(.easeInOut(duration: 0.18)) {
              scrollProxy.scrollTo(field, anchor: .center)
            }
          }
        }
      }

      Divider()

      HStack {
        Spacer()
        Button("Отмена") {
          requestDismiss()
        }
        .keyboardShortcut(.cancelAction)

        Button(original == nil ? "Создать" : "Сохранить") {
          save()
        }
        .buttonStyle(.borderedProminent)
        .keyboardShortcut(.defaultAction)
      }
      .padding()
    }
    .frame(minWidth: 460, maxWidth: .infinity, minHeight: 380, maxHeight: .infinity)
    .sheet(isPresented: $showingCustomProxyDiagnostic) {
      if let proxy = try? makeProxy() {
        let password = proxyPassword
        ProxyDiagnosticSheet(
          configuration: proxy,
          contextRevision: proxyPassword,
          paths: paths,
          readPassword: { password },
          snapshotIsCurrent: { true }
        )
      } else {
        VStack(spacing: 16) {
          Text("Проверь тип, адрес и порт прокси.")
          Button("Закрыть") { showingCustomProxyDiagnostic = false }
            .keyboardShortcut(.cancelAction)
        }.padding(24)
      }
    }
    .sheet(isPresented: $showingFolderPicker) {
      ProfileFolderPickerSheet(
        profileName:
          name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? NSLocalizedString("Новый профиль", comment: "Unnamed profile")
            : name,
        folders: folders,
        selectedFolderID: selectedFolderID
      ) { folderID in
        selectedFolderID = folderID
      }
    }
    .interactiveDismissDisabled(hasUnsavedChanges)
    .alert(
      "Отменить изменения?",
      isPresented: $showingDiscardConfirmation
    ) {
      Button("Продолжить редактирование", role: .cancel) {}
      Button("Отменить изменения", role: .destructive) {
        closeEditor()
      }
    } message: {
      Text("Несохранённые изменения профиля будут потеряны.")
    }
    .onAppear {
      let target = initialFocus ?? (original == nil ? .name : nil)
      guard let target else { return }
      if target == .note {
        showsNoteEditor = true
      }
      Task { @MainActor in
        await Task.yield()
        focusedField = target
      }
    }
    .onDisappear {
      proxyTestTask?.cancel()
      cancelProtocolDetection()
    }
    .onChange(of: usesProxy) { _, _ in
      proxyInputDidChange()
    }
    .onChange(of: proxyKind) { _, _ in
      proxyInputDidChange()
    }
    .onChange(of: proxyHost) { _, _ in
      clearValidation(for: .proxyHost)
      proxyInputDidChange()
    }
    .onChange(of: proxyPort) { _, _ in
      clearValidation(for: .proxyPort)
      proxyInputDidChange()
    }
    .onChange(of: engine) { _, value in
      invalidateProxyEvidence()
      if value == .webkit {
        cancelProtocolDetection()
        validationIssue = nil
        errorMessage = nil
      }
    }
    .onChange(of: proxyUsername) { _, _ in
      proxyInputDidChange()
    }
    .onChange(of: proxyPassword) { _, _ in
      clearValidation(for: .proxyPassword)
      proxyInputDidChange()
    }
    .onChange(of: proxyImportOrder) { _, _ in
      cancelProtocolDetection()
      proxyImportMessage = nil
      proxyImportFailed = false
    }
    .onChange(of: proxyImportText) { _, _ in
      cancelProtocolDetection()
    }
    .onChange(of: proxyEntryMode) { _, _ in
      cancelProtocolDetection()
    }
    .onChange(of: tags) { _, _ in
      clearValidation(for: .tags)
    }
    .onChange(of: note) { _, _ in
      clearValidation(for: .note)
    }
    .onChange(of: startURL) { _, _ in
      clearValidation(for: .startURL)
    }
  }

  private func requestDismiss() {
    if hasUnsavedChanges {
      showingDiscardConfirmation = true
    } else {
      closeEditor()
    }
  }

  private func closeEditor() {
    if let onClose {
      onClose()
    } else {
      dismiss()
    }
  }

  private var notePresentation: ProfileNotePresentation {
    ProfileNotePresentation.resolve(note)
  }

  private var folderPresentation: ProfileEditorFolderPresentation {
    ProfileEditorFolderPresentation.resolve(
      folders: folders,
      selectedFolderID: selectedFolderID
    )
  }

  @ViewBuilder
  private var folderControl: some View {
    if folderPresentation.offersSearchablePicker {
      LabeledContent("Папка") {
        Menu {
          ForEach(folderPresentation.quickOptions) { option in
            Button {
              selectedFolderID = option.folderID
            } label: {
              if option.isSelected {
                Label(option.folderID == nil ? NSLocalizedString("Без папки", comment: "Unfiled profiles") : option.title, systemImage: "checkmark")
              } else {
                Text(verbatim: option.folderID == nil ? NSLocalizedString("Без папки", comment: "Unfiled profiles") : option.title)
              }
            }
          }
          Divider()
          Button("Выбрать другую папку…") {
            Task { @MainActor in
              await Task.yield()
              showingFolderPicker = true
            }
          }
        } label: {
          Text(verbatim: selectedFolderID == nil ? NSLocalizedString("Без папки", comment: "Unfiled profiles") : folderPresentation.selectedTitle)
            .lineLimit(1)
        }
        .menuStyle(.borderlessButton)
        .accessibilityLabel("Папка профиля в NeAntik")
        .accessibilityValue(selectedFolderID == nil ? NSLocalizedString("Без папки", comment: "Unfiled profiles") : folderPresentation.selectedTitle)
        .accessibilityHint(
          "Показывает список папок и поиск по всем папкам"
        )
      }
    } else {
      Picker("Папка", selection: $selectedFolderID) {
        ForEach(folderPresentation.quickOptions) { option in
          Text(verbatim: option.folderID == nil ? NSLocalizedString("Без папки", comment: "Unfiled profiles") : option.title).tag(option.folderID)
        }
      }
      .pickerStyle(.menu)
      .accessibilityLabel("Папка профиля в NeAntik")
    }
  }

  @ViewBuilder
  private var noteEditor: some View {
    Button {
      let willExpand = !showsNoteEditor
      if reduceMotion {
        showsNoteEditor = willExpand
      } else {
        withAnimation(.easeInOut(duration: 0.18)) {
          showsNoteEditor = willExpand
        }
      }
      if willExpand {
        Task { @MainActor in
          await Task.yield()
          focusedField = .note
        }
      } else if focusedField == .note {
        focusedField = nil
      }
    } label: {
      HStack(spacing: 8) {
        Image(
          systemName: showsNoteEditor ? "chevron.down" : "chevron.right"
        )
        .font(.caption.weight(.semibold))
        Image(systemName: "note.text")
          .accessibilityHidden(true)
        Text("Заметка")
          .fontWeight(.semibold)
        Spacer()
        Text(
          notePresentation.collapsedSummary.isEmpty
            ? "Не добавлена"
            : "Добавлена"
        )
        .font(.caption)
        .foregroundStyle(.secondary)
      }
      .frame(maxWidth: .infinity, alignment: .leading)
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .accessibilityLabel("Заметка профиля")
    .accessibilityValue(
      showsNoteEditor
        ? "Развёрнуто"
        : (
          notePresentation.collapsedSummary.isEmpty
            ? "Свёрнуто, не добавлена"
            : "Свёрнуто, добавлена"
        )
    )
    .accessibilityHint(
      showsNoteEditor
        ? "Скрывает поле заметки"
        : "Показывает поле заметки"
    )

    if !showsNoteEditor,
      !notePresentation.collapsedSummary.isEmpty
    {
      Text(notePresentation.collapsedSummary)
        .font(.caption)
        .foregroundStyle(.secondary)
        .lineLimit(1)
        .truncationMode(.tail)
        .accessibilityLabel("Краткая заметка")
        .accessibilityValue(notePresentation.collapsedSummary)
    }

    if showsNoteEditor {
      ZStack(alignment: .topLeading) {
        TextEditor(text: $note)
          .focused($focusedField, equals: .note)
          .id(ProfileEditorField.note)
          .accessibilityLabel("Заметка профиля")
          .accessibilityHint(String(format: NSLocalizedString("До %ld символов", comment: "Maximum note length"), BrowserProfile.maximumNoteLength))
        if note.isEmpty {
          Text("Короткий контекст для этого профиля")
            .foregroundStyle(.tertiary)
            .padding(.horizontal, 6)
            .padding(.vertical, 8)
            .accessibilityHidden(true)
            .allowsHitTesting(false)
        }
      }
      .frame(minHeight: 96, idealHeight: 108, maxHeight: 120)

      HStack(alignment: .firstTextBaseline) {
        Text(verbatim: String(format: NSLocalizedString("%ld из %ld символов", comment: "Character count"), notePresentation.characterCount, BrowserProfile.maximumNoteLength))
          .foregroundStyle(
            notePresentation.validationMessage == nil
              ? Color.secondary
              : Color.red
          )
        Spacer()
        if notePresentation.utf8ByteCount >
          BrowserProfile.maximumNoteUTF8Bytes
        {
          Text(verbatim: String(format: NSLocalizedString("%ld из %ld байт", comment: "Byte count"), notePresentation.utf8ByteCount, BrowserProfile.maximumNoteUTF8Bytes))
          .foregroundStyle(.red)
        }
      }
      .font(.caption)

      if let message = notePresentation.validationMessage {
        Label(localizedEditorValidation(message), systemImage: "exclamationmark.circle.fill")
          .font(.caption)
          .foregroundStyle(.red)
          .accessibilityElement(children: .combine)
      }
    }
  }

  private var proxyImportOrderPicker: some View {
    Picker("Порядок", selection: $proxyImportOrder) {
      ForEach(ProxyImportOrder.allCases) { order in
        Text(verbatim: NSLocalizedString(order.title, comment: "Proxy field order")).tag(order)
      }
    }
    .pickerStyle(.menu)
    .accessibilityLabel("Расположение адреса прокси")
  }

  private var importProxyButton: some View {
    Button {
      importProxy(source: proxyImportText)
    } label: {
      Label("Заполнить поля из строки", systemImage: "checkmark.circle")
    }
    .disabled(isTesting || proxyImportText.isEmpty)
    .help("Разобрать строку из поля и заполнить настройки")
  }

  private var pasteProxyButton: some View {
    Button {
      importProxy(
        source: NSPasteboard.general.string(forType: .string) ?? ""
      )
    } label: {
      Label("Заполнить из буфера", systemImage: "doc.on.clipboard")
    }
    .disabled(isTesting)
    .help("Разобрать строку из буфера обмена и заполнить настройки")
  }

  private func makeProxy() throws -> ProxyConfiguration? {
    guard usesProxy else { return nil }
    guard let port = Int(proxyPort) else {
      throw NeAntikError.invalidProxy
    }
    let value = ProxyConfiguration(
      kind: proxyKind,
      host: proxyHost.trimmingCharacters(in: .whitespacesAndNewlines),
      port: port,
      username: proxyUsername.trimmingCharacters(
          in: .whitespacesAndNewlines
        )
    )
    guard value.isValid else {
      throw NeAntikError.invalidProxy
    }
    return value
  }

  private func save() {
    if usesProxy && proxyEntryMode == .paste {
      guard importProxy(source: proxyImportText) else { return }
    }
    if let issue = ProfileEditorValidation.firstIssue(
      name: name,
      tags: tags,
      note: note,
      startURL: startURL,
      usesProxy: usesProxy,
      proxyKind: proxyKind,
      proxyHost: proxyHost,
      proxyPort: proxyPort,
      proxyUsername: proxyUsername,
      proxyPassword: proxyPassword
    ) {
      presentValidation(issue)
      return
    }
    do {
      let cleanName = name.trimmingCharacters(in: .whitespacesAndNewlines)
      guard BrowserProfile.isValidName(cleanName),
        let cleanStartURL =
          BrowserLaunchBuilder.validatedStartURL(startURL)
      else {
        throw NeAntikError.invalidProfile
      }

      var profile = original ?? BrowserProfile(
        id: draftProfileID,
        name: cleanName
      )
      #if NEANTIK_CHROMIUM_ONLY
      guard original != nil || engine.isAvailableInBuild else {
        throw NeAntikError.invalidProfile
      }
      #endif
      profile.engine = engine
      profile.fontPolicy = engine == .chromium ? fontPolicy : .native
      profile.privacyPolicy = engine == .chromium ? privacyPolicy : .legacy
      profile.webKitMediaPolicy = engine == .webkit ? webKitMediaPolicy : .ask
      profile.webKitBlockPeerConnections = engine == .webkit && webKitBlockPeerConnections
      profile.name = cleanName
      profile.colorHex = colorHex
      profile.symbolName = symbolName
      guard let normalizedTags = BrowserProfile.normalizedTags(tags) else {
        throw ProfileTagsValidationError()
      }
      guard let normalizedNote = BrowserProfile.normalizedNote(note) else {
        throw NeAntikError.invalidProfile
      }
      profile.tags = normalizedTags
      profile.note = normalizedNote
      profile.startURL = cleanStartURL.absoluteString
      profile.startupMode = startupMode
      let proxySettings = ProfileEditorProxySettings.resolve(
        engine: engine,
        usesProxy: usesProxy,
        configuration: try makeProxy(),
        detectedProxy: detectedProxy
      )
      let proxy = proxySettings.configuration
      profile.proxy = proxy
      profile.webKitRelayOnly = engine == .webkit && proxy != nil && webKitRelayOnly
      let desiredWebKitRuntime = original.map {
        WebKitProfilePolicy.runtimeGenerationForEdit($0, proxy: proxy,
          ownedProxyAvailable: LiteWebKitProxyAvailability.editorProxyAvailable)
      } ?? WebKitProfilePolicy.runtimeGenerationForSave(
        engine: engine, proxy: proxy, previous: profile.webKitRuntimeGeneration,
        ownedProxyAvailable: LiteWebKitProxyAvailability.editorProxyAvailable)
      if let original, original.webKitRuntimeGeneration != desiredWebKitRuntime {
        throw WebKitProfileError.unsupported(
          "Смена режима сети WebKit требует нового профиля: хранилища системного и изолированного WebKit разделены. Старый профиль и его данные сохранены."
        )
      }
      profile.webKitRuntimeGeneration = desiredWebKitRuntime
      if profile.webKitRelayOnly && original?.webKitRelayOnly != true &&
          !WebKitPeerConnectionPolicy.productionRelayEnabled() {
        throw WebKitPeerConnectionPolicy.Failure.relayUnavailable
      }
      let locationMatchesProxy = proxySettings.appliesProxyContext
      profile.identity = profile.identity.replacingProxyContext(
        timezoneIdentifier: locationMatchesProxy
          ? detectedTimezone
          : nil,
        localeIdentifier: locationMatchesProxy
          ? detectedLocale
          : nil,
        evidence: locationMatchesProxy
          ? detectedProxyContextEvidence
          : nil
      )
      let passwordUpdate = ProxyPasswordUpdate.resolve(
        currentHasUsername: proxy?.username.isEmpty == false,
        originalHadUsername:
          original?.proxy?.username.isEmpty == false,
        enteredPassword: proxyPassword,
        originalPassword: originalProxyPassword,
        readFailed: proxyPasswordReadFailed
      )
      try onSave(profile, passwordUpdate, selectedFolderID)
      closeEditor()
    } catch {
      errorMessage = error.localizedDescription
    }
  }

  @ViewBuilder
  private func validationLabel(
    for field: ProfileEditorField
  ) -> some View {
    if validationIssue?.field == field,
      let message = validationIssue?.message
    {
      Label(localizedEditorValidation(message), systemImage: "exclamationmark.circle.fill")
        .font(.caption)
        .foregroundStyle(.red)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(localizedEditorValidation(message))
    }
  }

  private func localizedEditorValidation(_ message: String) -> String {
    let formats: [(String, String, [CVarArg])] = [
      ("Проверь теги: не больше \(BrowserProfile.maximumTagCount), до \(BrowserProfile.maximumTagLength) символов каждый.", "Проверь теги: не больше %ld, до %ld символов каждый.", [BrowserProfile.maximumTagCount, BrowserProfile.maximumTagLength]),
      ("Сократи заметку до \(BrowserProfile.maximumNoteLength) символов.", "Сократи заметку до %ld символов.", [BrowserProfile.maximumNoteLength]),
      ("Сократи заметку до \(BrowserProfile.maximumNoteUTF8Bytes) байт UTF-8.", "Сократи заметку до %ld байт UTF-8.", [BrowserProfile.maximumNoteUTF8Bytes]),
      ("Сократи пароль прокси до \(ProxyImportParser.maximumPasswordLength) символов и \(ProxyImportParser.maximumPasswordBytes) байт UTF-8.", "Сократи пароль прокси до %ld символов и %ld байт UTF-8.", [ProxyImportParser.maximumPasswordLength, ProxyImportParser.maximumPasswordBytes])
    ]
    if let match = formats.first(where: { $0.0 == message }) {
      return String(format: NSLocalizedString(match.1, comment: "Profile validation"), arguments: match.2)
    }
    return NSLocalizedString(message, comment: "Profile validation")
  }

  private func presentValidation(_ issue: ProfileEditorValidationIssue) {
    validationIssue = issue
    errorMessage = nil
    switch issue.field {
    case .startURL, .proxyHost, .proxyPort, .proxyPassword:
      showsAdvancedOptions = true
    case .name, .tags, .note:
      break
    }
    if issue.field == .note {
      showsNoteEditor = true
    }
    Task { @MainActor in
      await Task.yield()
      switch issue.field {
      case .name, .note, .startURL, .proxyHost, .proxyPort,
        .proxyPassword:
        focusedField = issue.field
      case .tags:
        focusedField = nil
      }
    }
  }

  private func clearValidation(for field: ProfileEditorField) {
    if validationIssue?.field == field {
      validationIssue = nil
    }
  }

  private func testProxy() {
    cancelProtocolDetection()
    if proxyEntryMode == .paste {
      guard importProxy(source: proxyImportText) else { return }
    }
    do {
      guard let proxy = try makeProxy() else { return }
      startProxyTest(
        configuration: proxy,
        password: proxyPassword
      )
    } catch {
      errorMessage = error.localizedDescription
    }
  }

  private func cancelProxyTest() {
    proxyTestTask?.cancel()
    proxyTestTask = nil
    isTesting = false
    proxyTestSucceeded = false
    testMessage = "Проверка отменена"
  }

  @discardableResult
  private func importProxy(source: String) -> Bool {
    do {
      let draft = try ProxyImportParser.parse(
        source,
        kind: proxyKind,
        order: proxyImportOrder
      )
      isApplyingProxyImport = true
      usesProxy = true
      proxyKind = draft.configuration.kind
      proxyHost = draft.configuration.host
      proxyPort = String(draft.configuration.port)
      proxyUsername = draft.configuration.username
      proxyPassword = draft.password
      proxyImportMessage = String(
        format: NSLocalizedString("Прокси распознан: %@. Соединение ещё не проверено; сверь тип и порт с провайдером.", comment: "Parsed proxy status"),
        draft.redactedSummary
      )
      proxyImportFailed = false
      proxyEntryMode = .manual
      errorMessage = nil

      Task { @MainActor in
        await Task.yield()
        proxyImportText = ""
        isApplyingProxyImport = false
      }
      return true
    } catch {
      isApplyingProxyImport = false
      proxyImportMessage = error.localizedDescription
      proxyImportFailed = true
      return false
    }
  }

  private func startProxyTest(
    configuration proxy: ProxyConfiguration,
    password: String
  ) {
    proxyTestTask?.cancel()
    isTesting = true
    testMessage = nil
    proxyTestSucceeded = false
    let testedEngine = engine
    proxyTestTask = Task {
        do {
          let observation = try await ProxyTester().probe(
            configuration: proxy,
            password: password
          )
          try Task.checkCancellation()
          await MainActor.run {
            guard !Task.isCancelled, engine == testedEngine else { return }
            let result = observation.result
            let location = result.locationSummary
            let hasCompleteRouteContext = ProxyHealthUpdatePolicy.success(observation).hasCompleteRouteContext
            testMessage = ProfileProxyTestPresentation.successMessage(
              location: location, hasCompleteRouteContext: hasCompleteRouteContext, engine: testedEngine
            )
            detectedProxy = proxy
            detectedTimezone = result.timezoneIdentifier
            detectedLocale = result.localeIdentifier
            detectedLocation = location.isEmpty ? nil : location
            detectedProxyContextEvidence = testedEngine == .chromium && hasCompleteRouteContext ? .from(
              observation.source,
              observedAt: observation.observedAt
            ) : nil
            isTesting = false
            proxyTestSucceeded = testedEngine == .webkit || hasCompleteRouteContext
            proxyTestTask = nil
          }
        } catch {
          guard !Task.isCancelled else { return }
          await MainActor.run {
            guard !Task.isCancelled, engine == testedEngine else { return }
            testMessage = error.localizedDescription
            isTesting = false
            proxyTestSucceeded = false
            proxyTestTask = nil
          }
        }
      }
  }

  private func invalidateProxyEvidence() {
    proxyTestTask?.cancel()
    proxyTestTask = nil
    isTesting = false
    testMessage = nil
    proxyTestSucceeded = false
    detectedProxy = nil
    detectedTimezone = nil
    detectedLocale = nil
    detectedLocation = nil
    detectedProxyContextEvidence = nil
  }

  private func proxyInputDidChange() {
    cancelProtocolDetection()
    guard !isApplyingProxyImport else { return }
    proxyImportMessage = nil
    proxyImportFailed = false
    invalidateProxyEvidence()
  }

  private var proxyProtocolControls: some View {
    VStack(alignment: .leading, spacing: 6) {
      HStack(spacing: 10) {
        if isDetectingProtocol {
          ProgressView().controlSize(.small).accessibilityHidden(true)
          Text("Определяем тип…").foregroundStyle(.secondary)
          Button("Отменить") { cancelProtocolDetection() }
            .help("Остановить определение типа и закрыть соединение")
        } else {
          Button("Определить тип без пароля") { detectProxyProtocol() }
            .disabled(isTesting || (proxyEntryMode == .paste && proxyImportText.isEmpty))
            .help("Подключиться к указанному адресу и порту. Логин и пароль не отправляются; профиль не сохраняется.")
        }
      }
      if isDetectingProtocol || protocolDiscovery.finding != nil {
        Text("Проба HTTP/SOCKS5 без логина и пароля. Это ещё не проверка доступа к сайтам.")
          .font(.caption).foregroundStyle(.secondary)
      }
      if let finding = protocolDiscovery.finding {
        Text(verbatim: NSLocalizedString(finding.message, comment: "Proxy type detection result")).font(.callout).foregroundStyle(.secondary)
          .fixedSize(horizontal: false, vertical: true)
        if let kind = finding.kind {
          Button(String(format: NSLocalizedString("Использовать %@", comment: "Use detected proxy protocol"), kind.title)) { applyDetectedProtocol() }
            .disabled(isTesting || isDetectingProtocol)
        }
      }
      if let protocolDetectionError {
        Text(verbatim: NSLocalizedString(protocolDetectionError, comment: "Proxy type detection error")).font(.callout).foregroundStyle(.red)
          .fixedSize(horizontal: false, vertical: true)
      }
    }
  }

  private func currentProtocolEndpoint() throws -> ProxyProtocolEndpoint {
    guard usesProxy else { throw NeAntikError.invalidProxy }
    if proxyEntryMode == .paste {
      // Parsing is local. Neither the draft credentials nor Keychain are
      // passed into the detector, even when a pasted line includes them.
      let draft = try ProxyImportParser.parse(proxyImportText, kind: proxyKind, order: proxyImportOrder)
      return try .init(host: draft.configuration.host, port: draft.configuration.port)
    }
    guard let port = Int(proxyPort.trimmingCharacters(in: .whitespacesAndNewlines)) else { throw NeAntikError.invalidProxy }
    return try .init(host: proxyHost, port: port)
  }

  private func detectProxyProtocol() {
    guard !isTesting else { return }
    cancelProtocolDetection()
    do {
      let endpoint = try currentProtocolEndpoint()
      let request = protocolDiscovery.begin(endpoint: endpoint)
      protocolDetectionTask = Task { @MainActor in
        do {
          let finding = try await ProxyProtocolDetector().detect(endpoint: endpoint)
          try Task.checkCancellation()
          guard protocolDiscovery.finish(request, finding: finding, currentEndpoint: try? currentProtocolEndpoint()) else { return }
          protocolDetectionTask = nil
        } catch {
          guard !Task.isCancelled,
                protocolDiscovery.finish(request, finding: .unknown, currentEndpoint: try? currentProtocolEndpoint()) else { return }
          protocolDetectionTask = nil
        }
      }
    } catch {
      protocolDetectionError = "Проверь адрес, порт и формат строки прокси."
    }
  }

  private func applyDetectedProtocol() {
    guard let kind = protocolDiscovery.applicableKind(at: try? currentProtocolEndpoint()),
          !isTesting, !isDetectingProtocol else { return }
    if proxyEntryMode == .paste, !importProxy(source: proxyImportText) { return }
    cancelProtocolDetection()
    proxyKind = kind
    // The paste summary describes the parser's previous kind, not the newly
    // selected wire protocol. Do not retain a contradictory HTTP/SOCKS label.
    proxyImportMessage = nil
    proxyImportFailed = false
    invalidateProxyEvidence()
  }

  private func cancelProtocolDetection() {
    protocolDetectionTask?.cancel(); protocolDetectionTask = nil
    protocolDiscovery.invalidate(); protocolDetectionError = nil
  }

}

private struct ProfileTagsValidationError: LocalizedError {
  var errorDescription: String? {
    "Проверь теги: не больше \(BrowserProfile.maximumTagCount), до \(BrowserProfile.maximumTagLength) символов каждый."
  }
}
