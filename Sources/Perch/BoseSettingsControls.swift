import BoseCore
import BosePanel
import SwiftUI

struct BoseSettingsControls: View {
  @ObservedObject var model: BosePanelModel

  var body: some View {
    Group {
      if let modes = model.state.audioModes, !modes.modes.isEmpty {
        Section(L("オーディオモード", "Audio Modes")) {
          Picker(L("モード", "Mode"), selection: Binding(
            get: { modes.selectedSlot },
            set: { if let slot = $0 { model.selectMode(slot) } }
          )) {
            if !modes.modes.contains(where: { $0.slot == modes.selectedSlot }) {
              Text(L("不明", "Unknown")).tag(modes.selectedSlot)
            }
            ForEach(modes.modes) { mode in
              Text(mode.name).tag(Optional(mode.slot))
            }
          }
        }
      }
      if let eq = model.state.equalizer, !eq.bands.isEmpty {
        Section(L("イコライザー", "Equalizer")) {
          ForEach(eq.bands) { band in
            let title = name(for: band.bandId)
            let gain = "\(band.value > 0 ? "+" : "")\(band.value)"
            if band.range.lowerBound < band.range.upperBound {
              HeadphoneSettingSlider(
                title: title, value: band.value, valueLabel: gain, range: band.range, step: 1
              ) { value, isFinal in
                model.dragEqualizerBand(bandId: band.bandId, value: value, isFinal: isFinal)
              }
            } else {
              LabeledContent(title, value: gain)
            }
          }
        }
      }
      if model.state.spatial != nil || model.state.sidetone != nil {
        Section(L("ヘッドホンの設定", "Headphone Settings")) {
          if let spatial = model.state.spatial {
            Picker(L("Bose イマーシブオーディオ", "Bose Immersive Audio"), selection: Binding(
              get: { spatial }, set: model.setSpatial
            )) {
              Text(L("オフ", "Off")).tag(BmapNoiseControlSetting.Spatial.off)
              Text(L("固定", "Still")).tag(BmapNoiseControlSetting.Spatial.room)
              Text(L("ヘッド追従", "Motion")).tag(BmapNoiseControlSetting.Spatial.head)
            }
          }
          if let sidetone = model.state.sidetone {
            Picker(L("サイドトーン", "Sidetone"), selection: Binding(
              get: { sidetone }, set: model.setSidetone
            )) {
              Text(L("オフ", "Off")).tag(BoseSidetone.off)
              Text(L("低", "Low")).tag(BoseSidetone.low)
              Text(L("中", "Medium")).tag(BoseSidetone.medium)
              Text(L("高", "High")).tag(BoseSidetone.high)
            }
          }
        }
      }
    }
    .disabled(!model.state.acceptsWrites)
  }

  private func name(for band: UInt8) -> String {
    switch band {
    case BmapEqualizer.bassBandId: L("低音", "Bass")
    case BmapEqualizer.midBandId: L("中音", "Mid")
    case BmapEqualizer.trebleBandId: L("高音", "Treble")
    default: L("バンド \(band)", "Band \(band)")
    }
  }
}
