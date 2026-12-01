import AppKit
import NotchKit
import SwiftUI

struct NotchSettingsView: View {
  @ObservedObject var store: NotchAppearanceStore
  @ObservedObject var settings: AppSettingsStore

  private let limits = NotchAppearance.limits
  @State private var hasNotch = NSScreen.withNotch != nil

  var body: some View {
    Form {
      Section {
        Toggle(L("ノッチに表示", "Show in the notch"), isOn: $settings.isNotchEnabled)

        Picker(L("表示方法", "Display style"), selection: $settings.notchDisplayMode) {
          Text(L("常に表示", "Always show")).tag(NotchDisplayMode.always)
          Text(L("ホバーで表示", "Show on hover")).tag(NotchDisplayMode.onHover)
        }
        .pickerStyle(.menu)
        .help(hoverHelp)

        Toggle(
          L("全画面表示中は隠す", "Hide in full screen"),
          isOn: $settings.hidesNotchInFullScreen
        )
        .help(
          L(
            "ノッチのある画面でメニューバーが隠れると、ノッチも隠れます。",
            "Hides the notch when full screen hides the menu bar on its display."
          )
        )
      } header: {
        Text(L("表示", "Visibility"))
      } footer: {
        if !settings.isNotchEnabled {
          Text(L("機器は「ヘッドホン」から引き続き操作できます。", "You can still control your headphones in Headphones."))
        } else if settings.notchDisplayMode == .onHover {
          Text(hoverHelp)
        }
      }

      if !hasNotch {
        virtualNotchSection
      }

      Section {
        NotchGeometrySlider(
          title: L("左の張り出し", "Left extension"),
          value: binding(\.leadingExtension),
          range: limits.sideExtension
        )
        NotchGeometrySlider(
          title: L("右の張り出し", "Right extension"),
          value: binding(\.trailingExtension),
          range: limits.sideExtension
        )
        NotchGeometrySlider(
          title: L("高さの追加", "Extra height"),
          value: binding(\.closedHeightIncrease),
          range: limits.closedHeightIncrease
        )
        NotchGeometrySlider(
          title: L("下の角の半径", "Bottom corner radius"),
          value: binding(\.closedBottomCornerRadius),
          range: limits.cornerRadius
        )
      } header: {
        Text(L("閉じているとき", "Closed notch"))
      } footer: {
        Text(L("サイズはポイント単位で、調整はすぐに反映されます。", "Sizes are in points. Changes apply as you adjust them."))
      }

      Section(L("展開したとき", "Expanded notch")) {
        NotchGeometrySlider(
          title: L("幅", "Width"), value: binding(\.expandedWidth), range: limits.expandedWidth
        )
        NotchGeometrySlider(
          title: L("高さ", "Height"), value: binding(\.expandedHeight), range: limits.expandedHeight
        )
        NotchGeometrySlider(
          title: L("下の角の半径", "Bottom corner radius"),
          value: binding(\.expandedBottomCornerRadius),
          range: limits.cornerRadius
        )
      }

      Section(L("共通", "Shared geometry")) {
        NotchGeometrySlider(
          title: L("上の角の半径", "Top corner radius"),
          value: binding(\.topCornerRadius),
          range: limits.cornerRadius
        )
        HStack {
          Spacer()
          Button(L("サイズを既定値に戻す", "Reset geometry to defaults")) { store.reset() }
        }
      }
    }
    .toggleStyle(.switch)
    .formStyle(.grouped)
    .onReceive(
      NotificationCenter.default.publisher(
        for: NSApplication.didChangeScreenParametersNotification
      )
    ) { _ in
      hasNotch = NSScreen.withNotch != nil
    }
  }

  private var virtualNotchSection: some View {
    Section {
      Toggle(
        L("仮想ノッチを表示", "Show a virtual notch"),
        isOn: $settings.isVirtualNotchEnabled
      )

      if settings.isVirtualNotchEnabled {
        NotchGeometrySlider(
          title: L("待機時の高さ", "Resting height"),
          value: binding(\.restingHeight),
          range: limits.restingHeight
        )
      }
    } header: {
      Text(L("仮想ノッチ", "Virtual notch"))
    } footer: {
      if settings.isVirtualNotchEnabled {
        Text(
          L(
            "画面上端中央のバーにポインタを載せると、ノッチが表示されます。クリックすると展開します。",
            "Point to the bar at the top of the screen to show the notch. Click to expand it."
          )
        )
      } else {
        Text(
          L(
            "ノッチのない画面の上端にバーを表示できます。",
            "Shows a bar at the top of a display without a built-in notch."
          )
        )
      }
    }
  }

  private var hoverHelp: String {
    L(
      "ノッチにポインタを載せると表示し、クリックすると展開します。機器の接続時にも約5秒間表示します。",
      "Point to the notch to show it, or click to expand it. It also appears for about 5 seconds when a device connects."
    )
  }

  private func binding(_ path: WritableKeyPath<NotchAppearance, CGFloat>) -> Binding<Double> {
    Binding(
      get: { Double(store.appearance[keyPath: path]) },
      set: { store.appearance[keyPath: path] = CGFloat($0) }
    )
  }
}

private struct NotchGeometrySlider: View {
  let title: String
  @Binding var value: Double
  let range: ClosedRange<CGFloat>
  @ScaledMetric(relativeTo: .body) private var valueWidth = 36.0

  var body: some View {
    LabeledContent(title) {
      HStack(spacing: 12) {
        Slider(value: $value, in: Double(range.lowerBound)...Double(range.upperBound)) {
          Text(title)
        }
        .labelsHidden()
        .accessibilityValue(L("\(roundedValue)ポイント", "\(roundedValue) points"))

        Text(roundedValue, format: .number)
          .monospacedDigit()
          .foregroundStyle(.secondary)
          .frame(minWidth: valueWidth, alignment: .trailing)
          .accessibilityHidden(true)
      }
      .frame(maxWidth: 260)
    }
  }

  private var roundedValue: Int { Int(value.rounded()) }
}
