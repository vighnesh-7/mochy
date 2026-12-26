import CoreGraphics
import Foundation
import ObjectiveC

/// The system volume and brightness bezels live in OSDUIHelper. Killing it on a real change
/// lets that process relaunch without drawing the side HUD, because the island already shows it.
enum SystemHUD {
    private typealias ShowImageIMP = @convention(c) (AnyObject, Selector, Int64, UInt32, UInt32, UInt32, UInt32, UInt32, Bool) -> Void

    private static let osd: (manager: AnyObject, selector: Selector, imp: ShowImageIMP)? = {
        guard dlopen("/System/Library/PrivateFrameworks/OSD.framework/OSD", RTLD_LAZY) != nil,
              let cls = NSClassFromString("OSDManager") as? NSObject.Type
        else { return nil }

        let sharedSel = NSSelectorFromString("sharedManager")
        guard cls.responds(to: sharedSel),
              let manager = cls.perform(sharedSel)?.takeUnretainedValue()
        else { return nil }

        let showSel = NSSelectorFromString("showImage:onDisplayID:priority:msecUntilFade:filledChiclets:totalChiclets:locked:")
        guard let method = class_getInstanceMethod(cls, showSel) else { return nil }
        let imp = unsafeBitCast(method_getImplementation(method), to: ShowImageIMP.self)
        return (manager, showSel, imp)
    }()

    static func hide() {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/bin/killall")
        task.arguments = ["OSDUIHelper"]
        task.standardOutput = FileHandle.nullDevice
        task.standardError = FileHandle.nullDevice
        try? task.run()
    }

    static func showVolume(_ level: Float, muted: Bool, displayID: CGDirectDisplayID = CGMainDisplayID()) {
        let image: Int64 = (muted || level <= 0.001) ? 4 : 3
        show(image: image, level: muted ? 0 : level, displayID: displayID)
    }

    static func showBrightness(_ level: Float, displayID: CGDirectDisplayID = CGMainDisplayID()) {
        show(image: 1, level: level, displayID: displayID)
    }

    private static func show(image: Int64, level: Float, displayID: CGDirectDisplayID) {
        guard let osd else { return }
        let clamped = max(0, min(1, level))
        let total: UInt32 = 100
        let filled = UInt32((clamped * Float(total)).rounded())
        osd.imp(osd.manager, osd.selector, image, displayID, 0x1f4, 1000, filled, total, false)
    }
}
