import AppKit
import SwiftUI
import TandemSession
import UniformTypeIdentifiers

struct RuleEditorUnavailableNotice: View {
  enum Reason: Equatable {
    case noDevice
    case unsupportedDevice(modelName: String?)
  }

  let reason: Reason

  var body: some View {
    Text(message)
      .font(.callout)
      .foregroundStyle(.secondary)
  }

  private var message: String {
    switch reason {
    case .noDevice:
      L("ルールを追加するには、対応するヘッドホンを接続してください。",
        "Connect supported headphones to add rules.")
    case .unsupportedDevice(let modelName):
      if let modelName {
        L("\(modelName) はルールに対応していません。", "\(modelName) does not support rules.")
      } else {
        L("接続中の機器はルールに対応していません。", "The connected device does not support rules.")
      }
    }
  }
}

struct AddSoundRuleSheet: View {
  private enum SourceType: Hashable {
    case site, app
  }

  private struct AppChoice: Identifiable {
    let id: String
    let name: String
  }

  @Environment(\.dismiss) private var dismiss
  @ObservedObject var settings: AppSettingsStore
  @ObservedObject var model: AppModel
  let service: SessionService
  let kind: RuleListSection.Kind
  @State private var deviceModel: String?
  @State private var deviceEpoch: SessionEpoch?
  @State private var availableApps: [AppChoice]
  @State private var sourceType = SourceType.site
  @State private var site = ""
  @State private var appID = SoundRule.knownApps[0].bundleID
  @State private var otherApps: [AppChoice] = []
  @State private var artist = ""
  @State private var noise = SoundRule.NoiseAction.keep
  @State private var preset = -1
  @State private var listening = SoundRule.ListeningAction.keep

  init(settings: AppSettingsStore, model: AppModel, service: SessionService, kind: RuleListSection.Kind) {
    self.settings = settings
    self.model = model
    self.service = service
    self.kind = kind
    _deviceModel = State(initialValue: model.panel.summary.modelName)
    _deviceEpoch = State(initialValue: model.ruleEditorEpoch)
    _availableApps = State(initialValue: Self.currentAppChoices)
  }

  var body: some View {
    VStack(spacing: 0) {
      Text(L("ルールを追加", "Add Rule"))
        .font(.headline)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding([.top, .horizontal], 20)

      Form {
        Section(L("条件", "When")) {
          triggerEditor
          if isDuplicate {
            Text(L("この機種には同じ条件のルールがあります。", "This device already has a rule for this trigger."))
              .font(.callout)
              .foregroundStyle(.secondary)
          }
        }

        Section {
          LabeledContent(L("対象機種", "Device"), value: RuleDisplay.deviceScopeLabel(deviceModel))
          RuleActionEditor(
            model: model, service: service, noise: $noise, preset: $preset, listening: $listening
          )
        } header: {
          Text(L("サウンド設定", "Sound Settings"))
        } footer: {
          if model.panel.summary.acceptsWrites {
            Text(L("変更を試聴できます。閉じると元の設定に戻ります。",
                   "Changes preview live. Closing restores your previous settings."))
          } else {
            Text(L("接続中の機器は読み取り専用です。ルールは保存できます。",
                   "This device is read-only. You can still save the rule."))
          }
        }
      }
      .formStyle(.grouped)
      .defaultFocus($focus, kind == .artist ? .artist : .website)

      Divider()
      HStack {
        Spacer()
        Button(L("キャンセル", "Cancel")) { dismiss() }
          .keyboardShortcut(.cancelAction)
        Button(L("追加", "Add"), action: addRule)
          .keyboardShortcut(.defaultAction)
          .disabled(!canAddRule)
      }
      .padding(16)
    }
    .frame(width: 450, height: 415)
    .onChange(of: deviceIsAvailable, initial: true) { _, available in
      if !available { dismiss() }
    }
  }

  private enum Field: Hashable { case website, artist }
  @FocusState private var focus: Field?

  @ViewBuilder
  private var triggerEditor: some View {
    switch kind {
    case .artist:
      TextField(L("アーティスト名", "Artist Name"), text: $artist)
        .focused($focus, equals: .artist)
    case .source:
      Picker(L("種類", "Type"), selection: $sourceType) {
        Text(L("ウェブサイト", "Website")).tag(SourceType.site)
        Text(L("アプリ", "App")).tag(SourceType.app)
      }
      .pickerStyle(.segmented)

      switch sourceType {
      case .site:
        TextField(L("ウェブサイト", "Website"), text: $site, prompt: Text("example.com"))
          .focused($focus, equals: .website)
      case .app:
        Picker(L("アプリ", "App"), selection: $appID) {
          ForEach(appChoices) { app in
            Text(app.name).tag(app.id)
          }
        }

        Button(L("別のアプリを選択…", "Choose Another App…"), action: pickAppFromDisk)
      }
    }
  }

  private static var currentAppChoices: [AppChoice] {
    let known = SoundRule.knownApps.map { AppChoice(id: $0.bundleID, name: $0.title) }
    let running = NSWorkspace.shared.runningApplications.compactMap { app -> AppChoice? in
      guard app.activationPolicy == .regular, let id = app.bundleIdentifier else { return nil }
      return AppChoice(id: id, name: app.localizedName ?? id)
    }
    var seen = Set([Bundle.main.bundleIdentifier].compactMap { $0 })
    return (known + running).filter { seen.insert($0.id).inserted }
  }

  private var appChoices: [AppChoice] {
    let existingIDs = Set(availableApps.map(\.id))
    return availableApps + otherApps.filter { !existingIDs.contains($0.id) }
  }

  private func pickAppFromDisk() {
    let panel = NSOpenPanel()
    panel.directoryURL = URL(fileURLWithPath: "/Applications")
    panel.allowedContentTypes = [.application]
    panel.allowsMultipleSelection = false
    guard panel.runModal() == .OK, let url = panel.url,
      let bundle = Bundle(url: url), let id = bundle.bundleIdentifier, id != Bundle.main.bundleIdentifier
    else { return }
    let name = (bundle.localizedInfoDictionary?["CFBundleDisplayName"] as? String)
      ?? (bundle.infoDictionary?["CFBundleName"] as? String)
      ?? url.deletingPathExtension().lastPathComponent
    otherApps.removeAll { $0.id == id }
    otherApps.append(AppChoice(id: id, name: name))
    appID = id
  }

  private var trigger: SoundRule.Trigger? {
    switch kind {
    case .artist:
      let name = artist.trimmingCharacters(in: .whitespacesAndNewlines)
      return ArtistMatch.normalize(name).isEmpty ? nil : .artist(name)
    case .source:
      switch sourceType {
      case .site: return SiteWatcher.normalizedSite(site).map(SoundRule.Trigger.site)
      case .app: return .app(appID)
      }
    }
  }

  private var isDuplicate: Bool {
    guard let trigger else { return false }
    return settings.rules.contains { rule in
      guard rule.deviceModel == deviceModel else { return false }
      if case .artist(let name) = trigger, case .artist(let existingName) = rule.trigger {
        return ArtistMatch.normalize(name) == ArtistMatch.normalize(existingName)
      }
      return rule.trigger == trigger
    }
  }

  private var deviceIsAvailable: Bool {
    model.supportsRules
      && model.panel.summary.modelName == deviceModel && model.ruleEditorEpoch == deviceEpoch
  }

  private var canAddRule: Bool {
    deviceIsAvailable && trigger != nil && !isDuplicate
      && (noise != .keep || preset >= 0 || listening != .keep)
  }

  private func addRule() {
    guard canAddRule, let trigger else { return }
    var rule = SoundRule(trigger: trigger)
    rule.deviceModel = deviceModel
    rule.noise = noise
    rule.equalizerPreset = UInt8(exactly: preset)
    rule.listening = listening
    settings.rules.append(rule)
    dismiss()
  }
}

/// Pickers preview the same actions that a matching rule will apply.
private struct RuleActionEditor: View {
  @ObservedObject var model: AppModel
  let service: SessionService
  @Binding var noise: SoundRule.NoiseAction
  /// -1 keeps the equaliser; anything else is a preset identifier.
  @Binding var preset: Int
  @Binding var listening: SoundRule.ListeningAction

  private var listeningBlocksEqualizer: Bool {
    listening == .backgroundMusic || listening == .cinema
  }

  var body: some View {
    if let reading = model.panel.noiseControl {
      Picker(L("ノイズ制御", "Noise Control"), selection: $noise) {
        ForEach(SoundRule.NoiseAction.allCases.filter {
          $0 == .keep || AppModel.noiseTarget($0, reading) != nil
        }, id: \.self) { action in
          Text(RuleDisplay.noiseLabel(action)).tag(action)
        }
      }
      .onChange(of: noise) { _, value in
        if model.panel.summary.acceptsWrites { model.previewNoise(value, using: service) }
      }
    }

    if let reading = model.panel.listeningMode {
      Picker(L("リスニングモード", "Listening Mode"), selection: $listening) {
        ForEach(SoundRule.ListeningAction.allCases.filter {
          $0 == .keep || AppModel.listeningTarget($0, reading) != nil
        }, id: \.self) { action in
          Text(RuleDisplay.listeningLabel(action)).tag(action)
        }
      }
      .onChange(of: listening) { _, value in
        if listeningBlocksEqualizer { preset = -1 }
        if model.panel.summary.acceptsWrites { model.previewListening(value, using: service) }
      }
    }

    if let reading = model.panel.equalizer, !reading.presets.isEmpty {
      Picker(L("イコライザー", "Equalizer"), selection: $preset) {
        Text(L("そのまま", "Keep")).tag(-1)
        ForEach(reading.presets.map(\.identifier), id: \.self) { identifier in
          Text(PresetDisplay.label(for: identifier)).tag(Int(identifier))
        }
      }
      .onChange(of: preset) { _, value in
        if model.panel.summary.acceptsWrites { model.previewEqualizerPreset(value, using: service) }
      }
      .disabled(listeningBlocksEqualizer)

      if listeningBlocksEqualizer {
        Text(L("BGM とシネマではイコライザーを使用できません。",
               "The equalizer is unavailable in Background Music and Cinema modes."))
          .font(.caption)
          .foregroundStyle(.secondary)
      }
    }
  }
}
