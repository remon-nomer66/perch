import AppKit
import BosePanel
import NotchKit
import ServiceManagement
import SwiftUI
import TandemSession

struct SettingsView: View {
  @ObservedObject var model: AppModel
  @ObservedObject var appearanceStore: NotchAppearanceStore
  @ObservedObject var settingsStore: AppSettingsStore
  @ObservedObject var updateChecker: UpdateChecker
  let service: SessionService
  @StateObject private var loginItem = LoginItemModel()
  @State private var destination: Destination? = .device

  private enum Destination: Hashable {
    case device, sources, artists, notch, app

    var title: String {
      switch self {
      case .device: L("ヘッドホン", "Headphones")
      case .sources: L("サイトとアプリ", "Sites & Apps")
      case .artists: L("アーティスト", "Artists")
      case .notch: L("ノッチ", "Notch")
      case .app: L("一般", "General")
      }
    }

    var symbol: String {
      switch self {
      case .device: "headphones"
      case .sources: "macwindow.on.rectangle"
      case .artists: "music.mic"
      case .notch: "menubar.rectangle"
      case .app: "gearshape"
      }
    }
  }

  var body: some View {
    NavigationSplitView {
      List(selection: $destination) {
        sidebarRow(.device)
        Section(L("自動切り替えルール", "Auto-switch Rules")) {
          sidebarRow(.sources)
          sidebarRow(.artists)
        }
        Section("Perch") {
          sidebarRow(.notch)
          sidebarRow(.app)
        }
      }
      .listStyle(.sidebar)
      .navigationSplitViewColumnWidth(min: 160, ideal: 186, max: 235)
      .navigationTitle(L("設定", "Settings"))
    } detail: {
      let page = destination ?? .device
      Group {
        switch page {
        case .device:
          GeneralTab(model: model, bose: model.bose, service: service)
        case .sources:
          RulesSettingsView(settings: settingsStore, model: model, service: service, kind: .source)
        case .artists:
          RulesSettingsView(settings: settingsStore, model: model, service: service, kind: .artist)
        case .notch:
          NotchSettingsView(store: appearanceStore, settings: settingsStore)
        case .app:
          AboutTab(updateChecker: updateChecker, settings: settingsStore, loginItem: loginItem)
        }
      }
      .navigationTitle(page.title)
    }
    .navigationSplitViewStyle(.balanced)
    .environment(\.locale, Locale(identifier: settingsStore.language.rawValue))
    .id(settingsStore.language)
  }

  private func sidebarRow(_ page: Destination) -> some View {
    Label(page.title, systemImage: page.symbol).tag(page)
  }
}

/// The compact pages shown by the notch.
extension AppModel {
  func panelPages(using service: SessionService) -> [PanelPage] {
    PanelPages.all(
      spatial: spatial,
      headTracking: headTracking,
      outputRoute: outputRoute,
      equalizer: panel.equalizer,
      noiseControl: panel.noiseControl,
      listeningMode: panel.listeningMode,
      applyNoiseControl: { [weak self] target in
        guard let self else { return }
        self.applyNoiseControl(target, using: service)
      },
      dragNoiseLevel: { [weak self] level, isFinal in
        guard let self else { return }
        self.dragNoiseLevel(level: level, isFinal: isFinal, using: service)
      },
      applyListening: { [weak self] target in
        guard let self else { return }
        self.applyListening(target, using: service)
      },
      applyEqualizerPreset: { [weak self] identifier in
        guard let self else { return }
        self.applyEqualizerPreset(identifier, using: service)
      },
      dragEqualizerBand: { [weak self] index, step, isFinal in
        guard let self else { return }
        self.dragEqualizerBand(index: index, step: step, isFinal: isFinal, using: service)
      },
      speakToChat: panel.speakToChat,
      applySpeakToChat: { [weak self] enabled in
        guard let self else { return }
        self.applySpeakToChat(enabled: enabled, using: service)
      },
      applySpeakToChatDetail: { [weak self] sensitivity, timeout in
        guard let self else { return }
        self.applySpeakToChatDetail(sensitivity: sensitivity, timeout: timeout, using: service)
      },
      sidetone: panel.sidetone,
      applySidetone: { [weak self] enabled in
        guard let self else { return }
        self.applySidetone(enabled: enabled, using: service)
      }
    )
  }

  /// The notch sheets for a connected Bose device, in the Sony pattern: the common
  /// (device-independent) sheet first, then one sheet per Bose feature the device actually
  /// declares — the same items the General tab's Bose cards show, and in the same order.
  /// A model that declares a feature gets its sheet; one that does not is simply absent,
  /// so the pager never stops on a dead sheet. The header (name, charge) and the media
  /// column are the notch's own and need nothing from here.
  func bosePanelPages(_ boseModel: BosePanelModel) -> [PanelPage] {
    var pages = PanelPages.commonPages(
      spatial: spatial, headTracking: headTracking, outputRoute: outputRoute
    )
    for kind in BoseNotchLayout.deviceSheets(for: boseModel.state) {
      pages.append(
        PanelPage(id: "bose-\(kind.rawValue)", content: AnyView(
          BosePanelSheet(model: boseModel, kind: kind)
        ))
      )
    }
    return pages
  }
}

/// The single source of truth for which Bose device sheets exist for a given state, so the
/// pager's stop count (decided in the refresh, before any view is built) and the sheets the
/// notch renders can never disagree. Noise control is deliberately absent — on the Ultra
/// family it lives on the listening mode, so the modes sheet is its one home.
@MainActor
enum BoseNotchLayout {
  static func deviceSheets(for state: BosePanelState) -> [BosePanelSheet.Kind] {
    var sheets: [BosePanelSheet.Kind] = []
    if state.equalizer != nil { sheets.append(.equalizer) }
    if state.audioModes?.modes.isEmpty == false { sheets.append(.modes) }
    if state.spatial != nil || state.sidetone != nil { sheets.append(.extras) }
    return sheets
  }

  /// Total notch stops for a Bose device: the common sheet(s) plus each declared feature.
  static func pageCount(for state: BosePanelState) -> Int {
    PanelPages.commonPageIDs.count + deviceSheets(for: state).count
  }
}

// MARK: - General (device controls)

private struct GeneralTab: View {
  @ObservedObject var model: AppModel
  @ObservedObject var bose: BoseDeviceController
  let service: SessionService

  @State private var diagnosticsExpanded = false

  private var controls: DeviceControls {
    DeviceControls(panel: model.panel, bosePanel: bose.panelModel)
  }

  private var isReadOnly: Bool { model.panel.summary.readOnlyReason != nil }

  var body: some View {
    Form {
      Section {
        DeviceStatusHeader(
          summary: model.panel.summary, battery: model.panel.battery,
          retry: { await service.session.handle(.manualRetry) }
        )
        if controls.drawsSonyPages, let caveat = model.panel.summary.caveat {
          Label(caveat, systemImage: "exclamationmark.triangle")
            .foregroundStyle(.secondary)
          if let reason = model.panel.summary.readOnlyReason {
            Text(L("原因: ", "Reason: ") + reason)
              .font(.footnote.monospaced())
              .foregroundStyle(.secondary)
              .textSelection(.enabled)
          }
        }
      }

      // Right under the status: a model nobody has verified is exactly when this is
      // wanted, so it is not left at the bottom of the page.
      if controls.drawsSonyPages {
        Section {
          DisclosureGroup(L("機器の診断", "Device Diagnostics"), isExpanded: $diagnosticsExpanded) {
            SupportIssueSection(
              gather: {
                let session = await service.session
                guard let fingerprint = await session.deviceFingerprint else { return nil }
                let captures = await session.supportCaptures()
                return (fingerprint, captures)
              },
              gestureSnapshot: { await service.session.gestureCaptures() }
            )
          }
        }
        // shortcut: opens again whenever the section is re-inserted (reconnect, tab switch)
        // even if closed by hand; keep the flag in AppModel if that proves annoying.
        .onChange(of: isReadOnly, initial: true) { _, readOnly in
          if readOnly { diagnosticsExpanded = true }
        }
      }

      switch controls {
      case .sony:
        SonySettingsControls(model: model, service: service)
      case .bose(let boseModel):
        BoseSettingsControls(model: boseModel)
      case .neither:
        EmptyView()
      }

      SpatialSettingsSection(
        controller: model.spatial, headTracking: model.headTracking, outputRoute: model.outputRoute
      )
    }
    .formStyle(.grouped)
  }
}

private struct DeviceStatusHeader: View {
  let summary: DeviceSummary
  let battery: BatteryLayout
  /// Fires the session's manual retry. Shown only in the two states the state
  /// machine leaves on an explicit ask.
  var retry: (() async -> Void)?

  @State private var isRetrying = false

  var body: some View {
    HStack(spacing: 14) {
      Image(systemName: "headphones")
        .font(.system(size: 29, weight: .regular))
        .foregroundStyle(.secondary)
        .accessibilityHidden(true)

      VStack(alignment: .leading, spacing: 3) {
        Text(summary.modelName ?? L("対応機器なし", "No supported device"))
          .font(.title3.weight(.semibold))
        Text(statusText)
          .font(.subheadline)
          .foregroundStyle(.secondary)
      }

      Spacer()
      if let retry, showsRetry {
        Button(L("再接続", "Reconnect")) {
          guard !isRetrying else { return }
          isRetrying = true
          Task {
            await retry()
            isRetrying = false
          }
        }
        .disabled(isRetrying)
      }
      if !batteryText.isEmpty {
        if case .single(let value?) = battery {
          let level = min(4, max(0, Int((Double(value) / 25).rounded()))) * 25
          Label("\(value)%", systemImage: "battery.\(level)percent")
            .monospacedDigit()
            .accessibilityLabel(batteryText)
        } else {
          Text(batteryText).monospacedDigit()
        }
      }
    }
    .padding(.vertical, 6)
  }

  /// The two states that do not resolve on their own: another host holding the
  /// session, and a retry budget already spent.
  private var showsRetry: Bool {
    switch summary.status {
    case .takenByAnotherDevice, .unreachable: true
    default: false
    }
  }

  private var statusText: String {
    switch summary.status {
    case .noDevice: L("対応機器が音声の出力先になっていません", "No supported device is the sound output")
    case .connecting: L("接続しています", "Connecting")
    case .reading: L("機器の情報を読み取っています", "Reading device information")
    case .unverified: L("接続済み(未確認の機種)", "Connected (unverified model)")
    case .ready: L("接続済み", "Connected")
    case .takenByAnotherDevice: L("別の端末が操作しています", "Another device is in control")
    case .unreachable: L("機器に接続できませんでした", "Could not connect to the device")
    }
  }

  private var batteryText: String {
    switch battery {
    case .single(let value):
      value.map { "\(L("電池", "Battery")) \($0)%" } ?? ""
    case .leftRight(let left, let right, let charging):
      [
        left.map { "L \($0)%" },
        right.map { "R \($0)%" },
        charging.map { "\(L("ケース", "Case")) \($0)%" },
      ]
      .compactMap(\.self)
      .joined(separator: "  ")
    case .numbered(let cells):
      cells
        .compactMap { cell in cell.percent.map { "\(cell.slot) \($0)%" } }
        .joined(separator: "  ")
    case .unknown:
      ""
    }
  }
}

// MARK: - Application settings

private struct LoginSettingsRow: View {
  @ObservedObject var loginItem: LoginItemModel

  var body: some View {
    Toggle(
      L("ログイン時に起動", "Launch at login"),
      isOn: Binding(
        get: { loginItem.isEnabled },
        set: { loginItem.set($0) }
      )
    )
    if let message = loginItem.message {
      Text(message)
        .font(.callout)
        .foregroundStyle(.secondary)
    }
  }
}

/// Registers the app as a login item, and reports what actually happened: a binary
/// launched outside its bundle cannot register, and a toggle that silently pretended
/// otherwise would lie about the next login.
@MainActor
final class LoginItemModel: ObservableObject {
  @Published private(set) var isEnabled: Bool
  /// The failure is stored as the system's error description, not as the finished
  /// sentence: the sentence is composed at render time, so a language switch after
  /// the failure re-reads its `L(_:_:)` pair like every other string on screen.
  @Published private(set) var failureDescription: String?

  var message: String? {
    failureDescription.map { "\(L("変更できませんでした", "Could not change")): \($0)" }
  }

  init() {
    isEnabled = SMAppService.mainApp.status == .enabled
  }

  func set(_ enable: Bool) {
    do {
      if enable {
        try SMAppService.mainApp.register()
      } else {
        try SMAppService.mainApp.unregister()
      }
      failureDescription = nil
    } catch {
      failureDescription = error.localizedDescription
    }
    isEnabled = SMAppService.mainApp.status == .enabled
  }
}

// MARK: - About

private struct AboutTab: View {
  @ObservedObject var updateChecker: UpdateChecker
  @ObservedObject var settings: AppSettingsStore

  @ObservedObject var loginItem: LoginItemModel

  var body: some View {
    Form {
      Section {
        HStack(spacing: 12) {
          Image(nsImage: NSApplication.shared.applicationIconImage)
            .resizable()
            .interpolation(.high)
            .frame(width: 48, height: 48)
            .accessibilityHidden(true)
          VStack(alignment: .leading, spacing: 3) {
            Text(appName).font(.title3.weight(.semibold))
            Text("\(L("バージョン", "Version")) \(version)")
              .foregroundStyle(.secondary)
              .textSelection(.enabled)
          }
        }
        .padding(.vertical, 4)
      }
      Section(L("アプリケーション", "Application")) {
        Picker(L("言語", "Language"), selection: $settings.language) {
          ForEach(AppLanguage.allCases, id: \.self) { language in
            Text(language.nativeName).tag(language)
          }
        }
        LoginSettingsRow(loginItem: loginItem)
      }
      Section(L("ソフトウェアアップデート", "Software Update")) {
        Toggle(L("起動時に更新を確認", "Check for updates at launch"), isOn: $settings.checksForUpdatesAtLaunch)
        HStack {
          Label(updateHeadline, systemImage: updateGlyph)
          Spacer()
          if updateChecker.status == .checking {
            ProgressView().controlSize(.small)
          }
          Button(L("更新を確認", "Check for Updates")) {
            Task { await updateChecker.checkNow() }
          }
          .disabled(updateChecker.status == .checking)
        }
        if case .available(let info) = updateChecker.status {
          Text(updateDetail(info))
          HStack {
            Button(L("ダウンロード", "Download")) { NSWorkspace.shared.open(info.bestDownloadURL) }
            Button(L("リリースノート", "Release Notes")) { NSWorkspace.shared.open(info.releaseURL) }
            Spacer()
            Button(L("このバージョンを飛ばす", "Skip This Version")) { updateChecker.skipAvailable() }
          }
          Text(L(
            "ダウンロードしたDMGを開き、Perchをアプリケーションフォルダにドラッグして置き換えてください。",
            "Open the downloaded DMG and drag Perch into Applications to replace it."
          )).foregroundStyle(.secondary)
        } else if case .failed(let reason) = updateChecker.status {
          Text(Self.failureText(reason)).foregroundStyle(.secondary)
        }
      }
      Section {
        DisclosureGroup(L("このアプリについて", "About this app")) {
          Text(L(
            "Perchは有志が開発する非公式のヘッドホン操作アプリです。ソニーグループ株式会社およびその関連会社とは無関係で、同社の提供・承認・後援を受けていません。製品名・商標は各権利者に帰属します。",
            "Perch is an unofficial headphone utility built by volunteers. It is independent of Sony Group Corporation and its affiliates, who do not provide, endorse or sponsor it. Product names and trademarks belong to their respective owners."
          ))
          .font(.callout)
          .foregroundStyle(.secondary)
        }
      }
    }
    .formStyle(.grouped)
    .toggleStyle(.switch)
  }

  private var updateGlyph: String {
    switch updateChecker.status {
    case .available: "arrow.down.circle.fill"
    case .upToDate: "checkmark.circle.fill"
    case .failed: "exclamationmark.triangle.fill"
    default: "arrow.triangle.2.circlepath"
    }
  }

  private var updateHeadline: String {
    switch updateChecker.status {
    case .idle: L("利用可能なアップデート", "Available updates")
    case .checking: L("確認しています…", "Checking…")
    case .upToDate: L("最新です", "Up to date")
    case .available: L("新しいバージョンがあります", "An update is available")
    case .failed: L("更新を確認できませんでした", "Couldn’t check for updates")
    }
  }

  private func updateDetail(_ info: ReleaseInfo) -> String {
    L(
      "バージョン \(info.version) が公開されています（現在 \(version)）。",
      "Version \(info.version) is available (you have \(version))."
    )
  }

  private static func failureText(_ reason: UpdateCheckFailure) -> String {
    switch reason {
    case .offlineOrUnreachable:
      L(
        "ネットワークに接続できませんでした。時間をおいて再度お試しください。",
        "Couldn’t reach the network. Please try again later."
      )
    case .developmentBuild:
      L("開発ビルドのため確認できません。", "Can’t check for updates from a development build.")
    case .malformedResponse:
      L("応答を読み取れませんでした。", "Couldn’t read the response from the server.")
    }
  }

  private var appName: String {
    Bundle.main.object(forInfoDictionaryKey: "CFBundleName") as? String ?? "Perch"
  }

  /// `swift run` executes the bare binary, whose bundle carries no version; saying
  /// "development build" is more honest than inventing a number for it.
  private var version: String {
    let short = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
    let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String
    switch (short, build) {
    case (let short?, let build?): return "\(short) (\(build))"
    case (let short?, nil): return short
    default: return L("開発ビルド", "development build")
    }
  }
}
