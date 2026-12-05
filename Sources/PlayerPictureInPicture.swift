import AVFoundation
import AVKit
import Combine

/// 把当前播放器的 AVPlayerLayer 交给系统画中画控制器。
/// AVPlayerLayer 由 SwiftUI 的 UIViewRepresentable 创建，这里只做弱引用。
final class PlayerPictureInPicture: NSObject, ObservableObject {
    static let shared = PlayerPictureInPicture()

    @Published private(set) var isActive = false

    private weak var layer: AVPlayerLayer?
    private var controller: AVPictureInPictureController?

    var isSupported: Bool {
        AVPictureInPictureController.isPictureInPictureSupported()
    }

    func attach(layer newLayer: AVPlayerLayer) {
        if self.layer === newLayer, controller != nil { return }
        layer = newLayer
        let controller = AVPictureInPictureController(playerLayer: newLayer)
        controller?.delegate = self
        // 直播源和点播都允许进画中画，进度条由系统控制。
        controller?.canStartPictureInPictureAutomaticallyFromInline = false
        self.controller = controller
    }

    func detach() {
        controller?.stopPictureInPicture()
        controller = nil
        layer = nil
        isActive = false
    }

    func toggle() {
        guard let controller else { return }
        if controller.isPictureInPictureActive {
            controller.stopPictureInPicture()
        } else {
            controller.startPictureInPicture()
        }
    }
}

extension PlayerPictureInPicture: AVPictureInPictureControllerDelegate {
    func pictureInPictureControllerDidStartPictureInPicture(_ controller: AVPictureInPictureController) {
        DispatchQueue.main.async { self.isActive = true }
    }

    func pictureInPictureControllerDidStopPictureInPicture(_ controller: AVPictureInPictureController) {
        DispatchQueue.main.async { self.isActive = false }
    }

    func pictureInPictureController(
        _ controller: AVPictureInPictureController,
        failedToStartPictureInPictureWithError error: Error
    ) {
        DispatchQueue.main.async { self.isActive = false }
    }
}
