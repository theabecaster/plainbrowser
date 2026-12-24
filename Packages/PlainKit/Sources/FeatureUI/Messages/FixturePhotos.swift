#if os(iOS) && DEBUG
import BrowserCore
import Foundation
import Messages
import UIKit

/// `-PlainFixturePhotos` (Debug builds): made-up profile photos for the fixtures' people, so
/// captures show avatars with photos beside ones with initials. Abstract portraits (a head and
/// shoulders on a wash), drawn here: no real faces ship in the app.
public enum FixturePhotos {
    public static let argument = "-PlainFixturePhotos"

    public static var isRequested: Bool { ProcessInfo.processInfo.arguments.contains(argument) }

    /// The fixtures' accounts that get a photo; the others keep their initial.
    private static let people: [(id: String, hue: CGFloat)] = [
        // `MessagesService.preview()` and the Passport's fixtures.
        ("00000000-0000-7000-8000-000000000001", 0.58), ("00000000-0000-7000-8000-000000000002", 0.04),
        ("00000000-0000-7000-8000-000000000004", 0.33), ("00000000-0000-7000-8000-000000000005", 0.75),
        ("00000000-0000-7000-8000-000000000006", 0.12),
        // `MessagesFixtureModel` (`-PlainMessagesDesign`).
        ("00000000-0000-4000-8000-000000000000", 0.58), ("00000000-0000-4000-8000-000000000001", 0.04),
        ("00000000-0000-4000-8000-000000000003", 0.9), ("00000000-0000-4000-8000-000000000004", 0.45),
        ("00000000-0000-4000-8000-000000000006", 0.12),
    ]

    /// The user's own made-up photo, for the Passport's fixture profile.
    public static var own: Data? { isRequested ? portrait(hue: 0.58) : nil }

    /// Puts the photos where every avatar looks (`ProfilePhotos`), once.
    @MainActor public static func installIfRequested() {
        guard isRequested, !installed else { return }
        installed = true
        let directory = FileManager.default.temporaryDirectory.appending(path: "fixture-photos", directoryHint: .isDirectory)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var files = [String: ProfilePhotoFile]()
        for person in people {
            guard let jpeg = portrait(hue: person.hue) else { continue }
            let url = directory.appending(path: person.id + ".jpg")
            try? jpeg.write(to: url, options: .atomic)
            files[person.id] = ProfilePhotoFile(url: url, id: "fixture-\(person.id)-\(person.hue)")
        }
        ProfilePhotos.shared.set(files)
    }

    @MainActor private static var installed = false

    /// `-PlainMessagesGroupPhoto preset…`: Run club (else the list's first group) gets a made-up photo (a group
    /// of people on a hill), so captures show a group with a photo beside ones without.
    @MainActor public static func installGroupPhotoIfRequested(in conversations: [ChatSummary]) {
        guard GroupPhotoDebug.mode?.hasPrefix("preset") == true, let group = conversations.first(where: { $0.isGroup && $0.title == "Run club" }) ?? conversations.first(where: \.isGroup)
        else { return }
        let id = group.id.uuidString
        guard let image = landscape() else { return }
        // Made into a JPEG and written off the main thread, then shown.
        Task.detached(priority: .userInitiated) {
            guard let jpeg = PassportPhoto.square(image, crop: CGRect(x: 160, y: 0, width: 640, height: 640)) else { return }
            let url = FileManager.default.temporaryDirectory.appending(path: "plain-fixture-group-preset.jpg")
            guard (try? jpeg.write(to: url, options: .atomic)) != nil else { return }
            await MainActor.run { ProfilePhotos.shared.put(ProfilePhotoFile(url: url, id: "fixture-group-preset"), forGroup: id) }
        }
    }

    /// A 320-pixel square portrait in one hue: a soft wash, a head and shoulders lighter on it.
    public static func portrait(hue: CGFloat) -> Data? {
        let side = CGFloat(FixedChoices.profilePhotoSide)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        let image = UIGraphicsImageRenderer(size: CGSize(width: side, height: side), format: format).image { context in
            let cg = context.cgContext
            let top = UIColor(hue: hue, saturation: 0.45, brightness: 0.85, alpha: 1)
            let bottom = UIColor(hue: (hue + 0.08).truncatingRemainder(dividingBy: 1), saturation: 0.6, brightness: 0.55, alpha: 1)
            let gradient = CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB), colors: [top.cgColor, bottom.cgColor] as CFArray, locations: [0, 1])!
            cg.drawLinearGradient(gradient, start: .zero, end: CGPoint(x: side * 0.3, y: side), options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
            UIColor(hue: hue, saturation: 0.18, brightness: 0.97, alpha: 0.92).setFill()
            cg.fillEllipse(in: CGRect(x: side * 0.34, y: side * 0.2, width: side * 0.32, height: side * 0.36))
            cg.fillEllipse(in: CGRect(x: side * 0.14, y: side * 0.62, width: side * 0.72, height: side * 0.62))
        }
        return image.jpegData(compressionQuality: 0.8)
    }

    /// A wide made-up photo for the crop circle's capture: a person outdoors at dusk, edge to edge
    /// (sky, sun, hills, ground), so it reads as one photo. A portrait pasted on a flat colour read
    /// as a small photo floating in the circle (review, 2026-12-07).
    public static func landscape() -> CGImage? {
        let size = CGSize(width: 960, height: 640)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        return UIGraphicsImageRenderer(size: size, format: format).image { context in
            let cg = context.cgContext
            let space = CGColorSpace(name: CGColorSpace.sRGB)
            let sky = CGGradient(colorsSpace: space, colors: [
                UIColor(red: 0.26, green: 0.42, blue: 0.70, alpha: 1).cgColor,
                UIColor(red: 0.93, green: 0.66, blue: 0.52, alpha: 1).cgColor,
            ] as CFArray, locations: [0, 1])!
            cg.drawLinearGradient(sky, start: .zero, end: CGPoint(x: 0, y: size.height * 0.62), options: [.drawsAfterEndLocation])
            // The sun low over the hills.
            UIColor(red: 1, green: 0.86, blue: 0.62, alpha: 1).setFill()
            cg.fillEllipse(in: CGRect(x: 640, y: 250, width: 120, height: 120))
            // Two hills, the far one hazier.
            UIColor(red: 0.42, green: 0.48, blue: 0.52, alpha: 1).setFill()
            cg.fillEllipse(in: CGRect(x: -200, y: 330, width: 900, height: 420))
            UIColor(red: 0.24, green: 0.34, blue: 0.27, alpha: 1).setFill()
            cg.fillEllipse(in: CGRect(x: 360, y: 380, width: 900, height: 420))
            UIColor(red: 0.16, green: 0.24, blue: 0.19, alpha: 1).setFill()
            cg.fill(CGRect(x: 0, y: 520, width: size.width, height: 120))
            // The person, a little off centre, as a photo is framed: head and shoulders in shadow.
            UIColor(red: 0.12, green: 0.14, blue: 0.18, alpha: 1).setFill()
            cg.fillEllipse(in: CGRect(x: 380, y: 230, width: 120, height: 140))
            cg.fillEllipse(in: CGRect(x: 300, y: 380, width: 280, height: 320))
        }.cgImage
    }
}
#endif
