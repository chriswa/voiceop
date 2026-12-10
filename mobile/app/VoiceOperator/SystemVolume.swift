import AVFoundation
import MediaPlayer
import UIKit

/// The phone's system volume, for "Operator, volume …" (2026-12-10; `PhoneVolume` on the Mac).
///
/// iOS reads it publicly (`AVAudioSession.outputVolume`, observed for changes) but lets an app set
/// it only through `MPVolumeView`, whose slider a person drags; setting that slider's value from
/// code is the long-standing, unsupported way. The view has to be in a window for the slider to
/// act, so it sits in the app's window, off screen. Whatever iOS does with it, the level reported
/// back is the one it then says.
@MainActor
final class SystemVolume {
    private let view = MPVolumeView(frame: CGRect(x: -2000, y: -2000, width: 200, height: 40))
    private var observation: NSKeyValueObservation?
    /// A change, by any hand: the buttons, Control Center, or this.
    var onChange: ((Float) -> Void)?

    var level: Float { AVAudioSession.sharedInstance().outputVolume }
    /// What the slider says, which follows the system volume: recorded beside `level`, in case iOS
    /// stops updating `outputVolume` in the background.
    var sliderLevel: Float? { slider?.value }

    private var slider: UISlider? { view.subviews.compactMap { $0 as? UISlider }.first }

    func start() {
        observation = AVAudioSession.sharedInstance().observe(\.outputVolume, options: [.new]) { [weak self] _, change in
            guard let value = change.newValue else { return }
            Task { @MainActor in self?.onChange?(value) }
        }
        mount()
    }

    /// Into a window; true if it has just gone in.
    @discardableResult
    func mount() -> Bool {
        guard view.superview == nil else { return false }
        let windows = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.flatMap(\.windows)
        guard let window = windows.first(where: \.isKeyWindow) ?? windows.first else { return false }
        view.alpha = 0.01
        view.isUserInteractionEnabled = false
        window.addSubview(view)
        return true
    }

    /// Asks iOS for `level` (0…1); false if there was no slider to ask with.
    func set(_ level: Float) -> Bool {
        let fresh = mount()
        guard let slider else { return false }
        let apply = {
            slider.setValue(level, animated: false)
            slider.sendActions(for: .valueChanged)
        }
        // Just put in a window, the slider acts only once it has been laid out there.
        if fresh { DispatchQueue.main.asyncAfter(deadline: .now() + 0.05, execute: apply) } else { apply() }
        return true
    }
}
