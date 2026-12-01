import SwiftUI
import TandemSession

struct RulesSettingsView: View {
  @ObservedObject var settings: AppSettingsStore
  @ObservedObject var model: AppModel
  let service: SessionService
  let kind: RuleListSection.Kind
  @State private var isAddingRule = false

  var body: some View {
    Form {
      Section {
        Toggle(isOn: $settings.isRulesEnabled) {
          Text(L("ルールを有効にする", "Enable rules"))
          Text(L("サイト、アプリ、アーティストに共通の設定です。", "Applies to website, app and artist rules."))
        }
      }

      RuleListSection(settings: settings, model: model, kind: kind)
      RuleAutomationSection()
    }
    .formStyle(.grouped)
    .toolbar {
      ToolbarItem(placement: .primaryAction) {
        Button {
          isAddingRule = true
        } label: {
          Label(L("ルールを追加", "Add Rule"), systemImage: "plus")
        }
        .labelStyle(.titleAndIcon)
        .help(L("ルールを追加", "Add Rule"))
        .disabled(!model.supportsRules)
      }
    }
    .sheet(isPresented: $isAddingRule, onDismiss: { model.endPreview(using: service) }) {
      AddSoundRuleSheet(settings: settings, model: model, service: service, kind: kind)
    }
    .onDisappear { model.endPreview(using: service) }
  }
}

/// Lists and reorders one kind of rule without disturbing the positions of other kinds.
struct RuleListSection: View {
  enum Kind {
    case source
    case artist

    func includes(_ trigger: SoundRule.Trigger) -> Bool {
      if case .artist = trigger { return self == .artist }
      return self == .source
    }

    var emptyDescription: String {
      switch self {
      case .source:
        L("サイトやアプリに合わせてヘッドホンの設定を切り替えられます。", "Add a rule to change your headphone settings for a website or app.")
      case .artist:
        L("再生中のアーティストに合わせてヘッドホンの設定を切り替えられます。", "Add a rule to change your headphone settings when an artist plays.")
      }
    }

    var priorityDescription: String {
      switch self {
      case .source:
        L("アプリがサイトより優先されます。同じ種類では上のルールが優先されます。",
          "App rules take priority over website rules. Within each type, the first matching rule wins.")
      case .artist:
        L("アーティストのルールがアプリやサイトより優先されます。複数のルールが一致した場合は、一番上のものを使います。",
          "Artist rules take priority over app and website rules. The first matching artist rule wins.")
      }
    }
  }

  @ObservedObject var settings: AppSettingsStore
  @ObservedObject var model: AppModel
  let kind: Kind

  private var rules: [SoundRule] {
    settings.rules.filter { kind.includes($0.trigger) }
  }

  var body: some View {
    Section {
      if rules.isEmpty {
        Text(kind.emptyDescription)
          .foregroundStyle(.secondary)
      }

      ForEach(Array(rules.enumerated()), id: \.element.id) { index, rule in
        RuleRow(
          rule: rule,
          isFirst: index == 0,
          isLast: index == rules.count - 1,
          moveUp: { move(rule, by: -1) },
          moveDown: { move(rule, by: 1) },
          delete: { settings.rules.removeAll { $0.id == rule.id } }
        )
      }

      if !model.supportsRules {
        RuleEditorUnavailableNotice(reason: model.ruleUnavailableReason)
      }
    } header: {
      Text(L("ルール", "Rules"))
    } footer: {
      Text(kind.priorityDescription)
        .font(.caption)
        .foregroundStyle(.secondary)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
  }

  private func move(_ rule: SoundRule, by offset: Int) {
    settings.rules = RuleOrdering.moving(settings.rules, id: rule.id, by: offset, within: rules)
  }
}

struct RuleAutomationSection: View {
  @ObservedObject private var automation = AutomationPermission.shared

  var body: some View {
    if automation.playerDenied || automation.browserDenied {
      Section {
        if automation.playerDenied {
          Label(L("ミュージックと Spotify の操作が許可されていません。", "Music and Spotify automation is blocked."),
                systemImage: "exclamationmark.triangle")
        }
        if automation.browserDenied {
          Label(L("ブラウザの操作が許可されていません。", "Browser automation is blocked."),
                systemImage: "exclamationmark.triangle")
        }
      } header: {
        Text(L("オートメーション", "Automation"))
      } footer: {
        Text(L("システム設定の「プライバシーとセキュリティ」＞「オートメーション」で許可できます。",
               "Allow access in System Settings under Privacy & Security → Automation."))
      }
    }
  }
}

private struct RuleRow: View {
  let rule: SoundRule
  let isFirst: Bool
  let isLast: Bool
  let moveUp: () -> Void
  let moveDown: () -> Void
  let delete: () -> Void

  var body: some View {
    HStack {
      VStack(alignment: .leading, spacing: 3) {
        Text(RuleDisplay.triggerLabel(rule.trigger))
          .fontWeight(.medium)
        Text(RuleDisplay.actionSummary(rule))
          .font(.callout)
          .foregroundStyle(.secondary)
        Text(RuleDisplay.deviceScopeLabel(rule.deviceModel))
          .font(.caption)
          .foregroundStyle(.secondary)
      }
      .accessibilityElement(children: .combine)

      Spacer(minLength: 12)

      Menu {
        Button(L("優先度を上げる", "Raise Priority"), action: moveUp)
          .disabled(isFirst)
        Button(L("優先度を下げる", "Lower Priority"), action: moveDown)
          .disabled(isLast)
        Divider()
        Button(L("ルールを削除", "Delete Rule"), role: .destructive, action: delete)
      } label: {
        Image(systemName: "ellipsis.circle")
      }
      .menuStyle(.borderlessButton)
      .fixedSize()
      .help(L("ルールの操作", "Rule actions"))
      .accessibilityLabel(
        L("\(RuleDisplay.triggerLabel(rule.trigger)) のルールの操作",
          "Actions for \(RuleDisplay.triggerLabel(rule.trigger))")
      )
    }
  }
}
