import AppKit
import SwiftUI
import TandemCore
import TandemSession

struct SonySettingsControls: View {
  @ObservedObject var model: AppModel
  let service: SessionService

  var body: some View {
    Group {
      if let noise = model.panel.noiseControl {
        noiseSection(noise)
      }

      if model.panel.listeningMode?.disablesEqualizer == true {
        Section(L("イコライザー", "Equalizer")) {
          Text(L(
            "リスニングモード中はイコライザーは無効です",
            "The equalizer is disabled while a listening mode is active"
          ))
          .foregroundStyle(.secondary)
        }
      } else if let equalizer = model.panel.equalizer {
        equalizerSection(equalizer)
      }

      if let listening = model.panel.listeningMode, !listening.features.isEmpty {
        listeningSection(listening)
      }

      if model.panel.speakToChat != nil || model.panel.sidetone?.isEnabled != nil {
        conversationSection
      }

      if model.panel.noiseControl == nil, model.panel.equalizer == nil,
        model.panel.listeningMode?.features.isEmpty != false,
        model.panel.speakToChat == nil, model.panel.sidetone?.isEnabled == nil
      {
        Section {
          Text(L("機器から操作情報を取得できませんでした", "Headphone controls are unavailable"))
            .foregroundStyle(.secondary)
        }
      }
    }
    .disabled(!model.panel.summary.isControllable || !model.panel.summary.acceptsWrites)
  }

  private enum NoiseMode: Hashable {
    case cancelling, ambient, off

    init(state: TandemNoiseControlState) {
      if !state.isActive { self = .off }
      else if state.isNoiseCancelling { self = .cancelling }
      else { self = .ambient }
    }

    func target(_ reading: NoiseControlReading, ambientMode: UInt8) -> TandemNoiseControlState {
      let range = reading.range(for: ambientMode)
      let level = ambientMode == reading.state.ambientMode
        ? reading.state.ambientLevel
        : min(max(reading.state.ambientLevel, range.lowerBound), range.upperBound)
      return TandemNoiseControlState(
        isActive: self != .off,
        isNoiseCancelling: self == .cancelling,
        ambientMode: ambientMode,
        ambientLevel: level,
        noiseAdaptation: reading.state.noiseAdaptation
      )
    }
  }

  private func noiseSection(_ reading: NoiseControlReading) -> some View {
    let mode = NoiseMode(state: reading.state)
    let ambientMode = reading.state.ambientMode
    let range = reading.range(for: ambientMode)

    return Section(L("ノイズコントロール", "Noise Control")) {
      let selection = Binding(
        get: { mode },
        set: { model.applyNoiseControl($0.target(reading, ambientMode: ambientMode), using: service) }
      )
      ViewThatFits(in: .horizontal) {
        noisePicker(reading, selection: selection)
          .pickerStyle(.segmented)
          .labelsHidden()
          .accessibilityLabel(L("ノイズコントロール", "Noise Control"))
        noisePicker(reading, selection: selection)
          .pickerStyle(.menu)
      }

      if mode == .ambient {
        if reading.hasAdjustableLevel, range.lowerBound < range.upperBound {
          HeadphoneSettingSlider(
            title: L("外音レベル", "Ambient Level"),
            value: reading.state.ambientLevel,
            valueLabel: "\(reading.state.ambientLevel)",
            range: range,
            step: reading.step(for: ambientMode)
          ) { level, isFinal in
            model.dragNoiseLevel(level: level, isFinal: isFinal, using: service)
          }
          .id(ambientMode)
        }

        if reading.supportsVoiceFocus {
          Toggle(
            L("声にフォーカス", "Focus on Voice"),
            isOn: Binding(
              get: { ambientMode == 1 },
              set: {
                model.applyNoiseControl(NoiseMode.ambient.target(reading, ambientMode: $0 ? 1 : 0), using: service)
              }
            )
          )
          .toggleStyle(.switch)
        }
      }
    }
  }

  private func noisePicker(_ reading: NoiseControlReading, selection: Binding<NoiseMode>) -> some View {
    Picker(L("モード", "Mode"), selection: selection) {
      if reading.supportsNoiseCancelling {
        Text(L("ノイズキャンセリング", "Noise Cancelling")).tag(NoiseMode.cancelling)
      }
      if reading.supportsAmbient {
        Text(L("外音取り込み", "Ambient Sound")).tag(NoiseMode.ambient)
      }
      Text(L("オフ", "Off")).tag(NoiseMode.off)
    }
  }

  private func equalizerSection(_ equalizer: EqualizerReading) -> some View {
    Section(L("イコライザー", "Equalizer")) {
      if !equalizer.presets.isEmpty {
        Picker(
          L("プリセット", "Preset"),
          selection: Binding(
            get: { equalizer.selectedPreset },
            set: { identifier in
              if let identifier, equalizer.presets.contains(where: { $0.identifier == identifier }) {
                model.applyEqualizerPreset(identifier, using: service)
              }
            }
          )
        ) {
          if equalizer.selectedPreset == nil {
            Text(L("不明", "Unknown")).tag(nil as UInt8?)
          } else if let selected = equalizer.selectedPreset,
            !equalizer.presets.contains(where: { $0.identifier == selected })
          {
            Text(PresetDisplay.label(for: selected)).tag(Optional(selected))
          }
          ForEach(equalizer.presets) { preset in
            Text(PresetDisplay.label(for: preset.identifier)).tag(Optional(preset.identifier))
          }
        }
      }

      let bands = Self.visibleBands(equalizer)
      if !bands.isEmpty {
        ViewThatFits(in: .horizontal) {
          equalizerBank(equalizer, bands: bands)
          ScrollView(.horizontal) {
            equalizerBank(equalizer, bands: bands)
          }
        }
      }

      if equalizer.presets.isEmpty, equalizer.bandSteps.isEmpty {
        Text(L("イコライザーの情報を取得できませんでした", "Equalizer information is unavailable"))
          .foregroundStyle(.secondary)
      }
    }
  }

  private func equalizerBank(_ equalizer: EqualizerReading, bands: [Int]) -> some View {
    HStack(alignment: .top, spacing: 4) {
      ForEach(bands, id: \.self) { index in
        let title = Self.bandLabel(equalizer, index: index)
        let decibels = equalizer.decibels(atBand: index)
        let gain = "\(decibels > 0 ? "+" : "")\(decibels)"
        let gainLabel = "\(gain) dB"

        VStack(spacing: 5) {
          Text(gain)
            .monospacedDigit()
            .accessibilityHidden(true)

          EqualizerBandSlider(
            title: title,
            value: equalizer.bandSteps[index],
            valueLabel: gainLabel,
            range: equalizer.stepRange,
            flatStep: equalizer.flatStep
          ) { step, isFinal in
            model.dragEqualizerBand(index: index, step: step, isFinal: isFinal, using: service)
          }
          .frame(width: 24, height: 76)
          .disabled(!equalizer.canEditBands || equalizer.stepRange.lowerBound == equalizer.stepRange.upperBound)

          Text(title)
            .font(.caption)
            .accessibilityHidden(true)
        }
        .foregroundStyle(.secondary)
        .fixedSize(horizontal: true, vertical: false)
        .frame(minWidth: 38, maxWidth: .infinity)
      }
    }
    .padding(.vertical, 3)
  }

  private static func visibleBands(_ equalizer: EqualizerReading) -> [Int] {
    let frequencies = equalizer.bandFrequencies
    // Some models report a reserved slot alongside the actual bands.
    guard frequencies.contains(where: { $0 > 0 }) else { return Array(equalizer.bandSteps.indices) }
    return equalizer.bandSteps.indices.filter { frequencies.indices.contains($0) && frequencies[$0] > 0 }
  }

  private static func bandLabel(_ equalizer: EqualizerReading, index: Int) -> String {
    if equalizer.bandFrequencies.indices.contains(index) {
      let hertz = equalizer.bandFrequencies[index]
      if hertz >= 1000 {
        return "\((Double(hertz) / 1000).formatted()) kHz"
      }
      if hertz > 0 {
        return "\(hertz) Hz"
      }
    }
    return L("バンド \(index + 1)", "Band \(index + 1)")
  }

  private func listeningSection(_ reading: TandemListeningReading) -> some View {
    Section(L("リスニングモード", "Listening Mode")) {
      Picker(
        L("モード", "Mode"),
        selection: Binding(
          get: { reading.selection },
          set: { model.applyListening($0, using: service) }
        )
      ) {
        Text(L("標準", "Standard")).tag(TandemListeningSelection.standard)
        if reading.hasBackgroundMusic {
          Text(L("BGM", "Background Music")).tag(TandemListeningSelection.backgroundMusic(reading.savedRoom))
        }
        if reading.hasCinema {
          Text(L("シネマ", "Cinema")).tag(TandemListeningSelection.cinema)
        }
      }

      if case .backgroundMusic(let room) = reading.selection {
        Picker(
          L("部屋", "Room"),
          selection: Binding(
            get: { room },
            set: { model.applyListening(.backgroundMusic($0), using: service) }
          )
        ) {
          Text(L("マイルーム", "My Room")).tag(TandemListeningRoom.small)
          Text(L("リビング", "Living Room")).tag(TandemListeningRoom.middle)
          Text(L("カフェ", "Cafe")).tag(TandemListeningRoom.large)
        }
      }
    }
  }

  private var conversationSection: some View {
    Section(L("通話・会話", "Calls & Conversation")) {
      if let reading = model.panel.speakToChat {
        Toggle(
          L("スピーク・トゥ・チャット", "Speak-to-Chat"),
          isOn: Binding(
            get: { reading.isEnabled },
            set: { model.applySpeakToChat(enabled: $0, using: service) }
          )
        )
        .toggleStyle(.switch)

        if reading.isEnabled {
          Picker(
            L("検出感度", "Detection Sensitivity"),
            selection: Binding(
              get: { reading.sensitivity },
              set: { model.applySpeakToChatDetail(sensitivity: $0, timeout: reading.timeout, using: service) }
            )
          ) {
            Text(L("自動", "Auto")).tag(TandemSpeakToChatSensitivity.automatic)
            Text(L("高", "High")).tag(TandemSpeakToChatSensitivity.high)
            Text(L("低", "Low")).tag(TandemSpeakToChatSensitivity.low)
          }

          Picker(
            L("会話モードの終了", "Conversation Timeout"),
            selection: Binding(
              get: { reading.timeout },
              set: { model.applySpeakToChatDetail(sensitivity: reading.sensitivity, timeout: $0, using: service) }
            )
          ) {
            ForEach(TandemSpeakToChatTimeout.allCases, id: \.self) { timeout in
              if let seconds = reading.capability.seconds(for: timeout) {
                Text(L("\(seconds)秒", "\(seconds) sec")).tag(timeout)
              } else {
                Text(L("解除まで", "No Limit")).tag(timeout)
              }
            }
          }
        }
      }

      if let sidetone = model.panel.sidetone, let enabled = sidetone.isEnabled {
        Toggle(
          L("通話中に自分の声を聞く", "Hear Your Own Voice on Calls"),
          isOn: Binding(
            get: { enabled },
            set: { model.applySidetone(enabled: $0, using: service) }
          )
        )
        .toggleStyle(.switch)
        .disabled(!sidetone.isControlEnabled)
      }
    }
  }
}

struct HeadphoneSettingSlider: View {
  let title: String
  let value: Int
  let valueLabel: String
  let range: ClosedRange<Int>
  let step: Int
  let apply: (Int, Bool) -> Void

  @State private var isEditing = false
  @State private var pendingValue: Int?

  var body: some View {
    LabeledContent {
      HStack(spacing: 10) {
        Slider(
          value: Binding(
            get: { Double(min(max(value, range.lowerBound), range.upperBound)) },
            set: { newValue in
              let next = Int(newValue.rounded())
              if isEditing { pendingValue = next }
              apply(next, !isEditing)
            }
          ),
          in: Double(range.lowerBound)...Double(range.upperBound),
          step: Double(step),
          onEditingChanged: { editing in
            isEditing = editing
            if !editing, let pendingValue {
              apply(pendingValue, true)
              self.pendingValue = nil
            }
          }
        ) {
          Text(title)
        }
        .labelsHidden()
        .accessibilityLabel(Text(title))
        .accessibilityValue(Text(valueLabel))

        Text(valueLabel)
          .foregroundStyle(.secondary)
          .monospacedDigit()
          .fixedSize()
          .accessibilityHidden(true)
      }
    } label: {
      Text(title)
        .accessibilityHidden(true)
    }
  }
}

private struct EqualizerBandSlider: NSViewRepresentable {
  @Environment(\.isEnabled) private var isEnabled

  let title: String
  let value: Int
  let valueLabel: String
  let range: ClosedRange<Int>
  let flatStep: Int
  let apply: (Int, Bool) -> Void

  func makeNSView(context: Context) -> BandSliderControl {
    let slider = BandSliderControl(frame: .zero)
    slider.isVertical = true
    slider.isContinuous = true
    slider.altIncrementValue = 1
    slider.target = slider
    slider.action = #selector(BandSliderControl.reportChange)
    return slider
  }

  func updateNSView(_ slider: BandSliderControl, context: Context) {
    slider.isEnabled = isEnabled
    slider.minValue = Double(range.lowerBound)
    slider.maxValue = Double(max(range.lowerBound + 1, range.upperBound))
    if #available(macOS 26.0, *) {
      slider.neutralValue = Double(flatStep)
    }
    slider.apply = apply
    slider.setAccessibilityLabel(title)
    slider.setAccessibilityValueDescription(valueLabel)
    if !slider.isTrackingMouse {
      slider.intValue = Int32(value)
    }
  }
}

private final class BandSliderControl: NSSlider {
  var apply: ((Int, Bool) -> Void)?
  private(set) var isTrackingMouse = false
  private var lastDragValue: Int?

  override func mouseDown(with event: NSEvent) {
    isTrackingMouse = true
    super.mouseDown(with: event)
    isTrackingMouse = false

    if let lastDragValue {
      self.lastDragValue = nil
      intValue = Int32(lastDragValue)
      apply?(lastDragValue, true)
    }
  }

  @objc func reportChange() {
    let value = Int(doubleValue.rounded())
    if isTrackingMouse {
      guard lastDragValue != value else { return }
      lastDragValue = value
    } else {
      intValue = Int32(value)
    }
    apply?(value, !isTrackingMouse)
  }
}
