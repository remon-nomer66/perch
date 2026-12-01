import SpatialAudioKit
import SwiftUI

/// The system-wide audio controls in the Device settings form.
struct SpatialSettingsSection: View {
  @ObservedObject var controller: SpatialAudioController
  @ObservedObject var headTracking: HeadTrackingController
  @ObservedObject var outputRoute: OutputRouteWatcher

  var body: some View {
    Section {
      if controller.isAvailable {
        audioControls
        trackingControls
      } else {
        Text(L("macOS 14.4以降が必要です。", "Requires macOS 14.4 or later."))
          .foregroundStyle(.secondary)
      }
    } header: {
      Text(L("空間オーディオ", "Spatial Audio"))
    } footer: {
      if controller.isAvailable {
        VStack(alignment: .leading, spacing: 4) {
          audioStatus
          trackingStatus
        }
        .fixedSize(horizontal: false, vertical: true)
      }
    }
    .task {
      if controller.isAvailable {
        await headTracking.loadCameras()
      }
    }
  }

  private var audioControls: some View {
    Group {
      Toggle(
        L("空間オーディオを有効にする", "Enable Spatial Audio"),
        isOn: Binding(get: { controller.isSwitchOn }, set: { controller.setEnabled($0) })
      )
      .disabled(!outputRoute.isHeadphones)
      .help(L("Macで再生する音を立体的に広げます。", "Adds a spatial sound field to audio playing on your Mac."))

      if controller.isEnabled {
        Toggle(L("自動バランス", "Auto balance"), isOn: $controller.autoBalance)
        Toggle(L("ゆらぎ", "Movement"), isOn: $controller.wander)
        Toggle(isOn: $controller.beat) {
          VStack(alignment: .leading, spacing: 2) {
            Text(L("拍に反応", "Beat reactive"))
            if controller.beat, let bpm = controller.estimatedBPM {
              Text(L("推定テンポ \(Int(bpm)) BPM", "Estimated tempo \(Int(bpm)) BPM"))
                .font(.caption)
                .monospacedDigit()
                .foregroundStyle(.secondary)
                .accessibilityLabel(L("推定テンポ 毎分\(Int(bpm))拍", "Estimated tempo \(Int(bpm)) beats per minute"))
            }
          }
        }
      }
    }
    .toggleStyle(.switch)
  }

  private var trackingControls: some View {
    Group {
      Toggle(
        L("カメラで頭の動きに追従", "Follow head movement with the camera"),
        isOn: Binding(get: { headTracking.isEnabled }, set: { headTracking.setEnabled($0) })
      )
      .toggleStyle(.switch)
      .disabled(!controller.isEnabled)
      .help(trackingHelp)

      cameraRow

      if controller.isEnabled, headTracking.isEnabled {
        Toggle(
          L("カメラからの距離も反映（実験的）", "Also track distance from the camera (experimental)"),
          isOn: $headTracking.distanceEnabled
        )
        .toggleStyle(.switch)
      }

      if controller.isEnabled, case .tracking = headTracking.status {
        LabeledContent(L("追跡中（カメラ使用中）", "Tracking (camera in use)")) {
          Button(L("再センター", "Recenter")) { headTracking.recenter() }
            .help(L("今向いている方向を正面に設定します。", "Use the direction you are facing as the new front."))
        }
      }
    }
  }

  private var cameraRow: some View {
    LabeledContent(L("カメラ", "Camera")) {
      if let cameras = headTracking.cameras {
        if let current = headTracking.effectiveCamera {
          if cameras.count > 1 || headTracking.isPreferredCameraMissing {
            cameraMenu(current: current, cameras: cameras)
          } else {
            Text(current.name)
              .foregroundStyle(.secondary)
          }
        } else {
          Text(L("カメラなし", "No camera"))
            .foregroundStyle(.secondary)
        }
      } else {
        Text(L("カメラを検索中…", "Looking for cameras…"))
          .foregroundStyle(.secondary)
      }
    }
  }

  private func cameraMenu(current: CameraDevice, cameras: [CameraDevice]) -> some View {
    Menu {
      // Selecting the current fallback must also let it replace an unplugged preference.
      ForEach(cameras) { camera in
        Toggle(
          camera.name,
          isOn: Binding(
            get: { camera.id == current.id },
            set: { _ in headTracking.selectCamera(id: camera.id) }
          )
        )
      }
    } label: {
      Text(current.name)
        .lineLimit(1)
        .truncationMode(.middle)
    }
    .accessibilityLabel(L("使用するカメラ", "Camera to use"))
    .accessibilityValue(current.name)
    .help(headTracking.isPreferredCameraMissing ? missingCameraNote : L("使用するカメラ", "Camera to use"))
  }

  @ViewBuilder
  private var audioStatus: some View {
    if !outputRoute.isHeadphones {
      Text(L("使用するにはヘッドホンかイヤホンを接続してください。", "Connect headphones or earbuds to use Spatial Audio."))
    }

    if controller.isStarting {
      Text(L("開始しています。許可を確認中です。", "Starting Spatial Audio and checking permission…"))
    }

    if let error = controller.errorMessage {
      warning(error)
    }
  }

  @ViewBuilder
  private var trackingStatus: some View {
    if headTracking.isPreferredCameraMissing {
      Text(missingCameraNote)
    }

    if controller.isEnabled {
      switch headTracking.status {
      case .off:
        Text(trackingHelp)
      case .requestingPermission:
        Text(L("カメラの許可を確認しています…", "Waiting for camera permission…"))
      case .calibrating:
        Text(L("較正中です。正面を向いたままお待ちください。", "Calibrating. Keep facing forward."))
      case .tracking:
        EmptyView()
      case .faceLost:
        Text(L("顔を見失ったため、音場をゆっくり正面に戻しています。", "Face lost. The sound field is easing back to the front."))
      case .facingAway:
        Text(L("後ろを向いているため、音場を背後に回しています。", "Facing away. The sound field is rotating behind you."))
      case .denied:
        warning(
          L(
            "カメラの使用を許可するには、システム設定の「プライバシーとセキュリティ」から「カメラ」を開き、Perchをオンにしてください。",
            "To allow camera access, turn on Perch under Privacy & Security → Camera in System Settings."
          )
        )
      case .failed(let message):
        warning(message)
      }
    } else if outputRoute.isHeadphones {
      Text(L("ヘッドトラッキングを使うには、空間オーディオをオンにしてください。", "Turn on Spatial Audio to use head tracking."))
    }
  }

  private var trackingHelp: String {
    L("頭を回しても音場が同じ位置に留まります。", "Keeps the sound field in place as you turn your head.")
  }

  private var missingCameraNote: String {
    L(
      "選んだカメラは未接続です。つなぎ直すと、そのカメラに戻ります。",
      "The chosen camera is disconnected. Perch switches back to it when it reconnects."
    )
  }

  private func warning(_ message: String) -> some View {
    Label(message, systemImage: "exclamationmark.triangle")
      .foregroundStyle(.primary)
  }
}
