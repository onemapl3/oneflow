import CoreLocation
import Foundation
import ImageIO
import Photos

/// What a photo says about itself: EXIF/TIFF/GPS from the file, plus the project's date and place.
struct PhotoInfo: Codable, Hashable {
    var make: String?
    var model: String?
    var lens: String?
    /// Millimetres.
    var focal: Double?
    var aperture: Double?
    /// Seconds.
    var shutter: Double?
    var iso: Int?
    var date: Date?
    var lat: Double?
    var lon: Double?
    /// Reverse-geocoded place, e.g. "中国 青山".
    var place: String?
    /// 1-based position in the collection (135 frame numbers).
    var frame: Int?
    /// The project item's own film (PItem.film); "" for a scan whose stock is unknown.
    var film: String?

    var hasExif: Bool { model != nil || focal != nil || aperture != nil || shutter != nil || iso != nil }

    /// Reads the image properties of the first image in a source.
    static func read(_ src: CGImageSource) -> PhotoInfo {
        let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any] ?? [:]
        return read(props: props)
    }

    static func read(props: [CFString: Any]) -> PhotoInfo {
        let tiff = props[kCGImagePropertyTIFFDictionary] as? [CFString: Any] ?? [:]
        let exif = props[kCGImagePropertyExifDictionary] as? [CFString: Any] ?? [:]
        let gps = props[kCGImagePropertyGPSDictionary] as? [CFString: Any] ?? [:]
        func str(_ v: Any?) -> String? {
            guard let s = (v as? String)?.trimmingCharacters(in: .whitespacesAndNewlines.union(.controlCharacters)), !s.isEmpty else { return nil }
            return s
        }
        func num(_ v: Any?) -> Double? {
            if let n = v as? NSNumber { return n.doubleValue }
            if let a = v as? [NSNumber] { return a.first?.doubleValue }
            return nil
        }
        var p = PhotoInfo()
        p.make = str(tiff[kCGImagePropertyTIFFMake])
        p.model = str(tiff[kCGImagePropertyTIFFModel])
        p.lens = str(exif[kCGImagePropertyExifLensModel])
        p.focal = num(exif[kCGImagePropertyExifFocalLength]).flatMap { $0 > 0 ? $0 : nil }
        p.aperture = num(exif[kCGImagePropertyExifFNumber]).flatMap { $0 > 0 ? $0 : nil }
        p.shutter = num(exif[kCGImagePropertyExifExposureTime]).flatMap { $0 > 0 ? $0 : nil }
        p.iso = num(exif[kCGImagePropertyExifISOSpeedRatings]).flatMap { $0 > 0 ? Int($0.rounded()) : nil }
        if let raw = str(exif[kCGImagePropertyExifDateTimeOriginal]) ?? str(tiff[kCGImagePropertyTIFFDateTime]) {
            p.date = Self.parseExifDate(raw)
        }
        if let la = num(gps[kCGImagePropertyGPSLatitude]), let lo = num(gps[kCGImagePropertyGPSLongitude]) {
            let ns = str(gps[kCGImagePropertyGPSLatitudeRef]) ?? "N"
            let ew = str(gps[kCGImagePropertyGPSLongitudeRef]) ?? "E"
            p.lat = ns.uppercased() == "S" ? -la : la
            p.lon = ew.uppercased() == "W" ? -lo : lo
        }
        return p
    }

    /// Fast thread-safe EXIF timestamp parser ("yyyy:MM:dd HH:mm:ss"), avoiding per-call DateFormatter allocations.
    private static let exifDateLock = NSLock()
    private static let exifDateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy:MM:dd HH:mm:ss"
        return f
    }()

    static func parseExifDate(_ raw: String) -> Date? {
        let b = Array(raw.utf8)
        if b.count >= 19, b[4] == 58, b[7] == 58, b[10] == 32, b[13] == 58, b[16] == 58 {
            func digits(_ i: Int, _ n: Int) -> Int? {
                var v = 0
                for k in i..<(i + n) {
                    let c = Int(b[k]) - 48
                    guard (0...9).contains(c) else { return nil }
                    v = v * 10 + c
                }
                return v
            }
            if let y = digits(0, 4), let mo = digits(5, 2), let d = digits(8, 2),
               let h = digits(11, 2), let mi = digits(14, 2), let s = digits(17, 2) {
                var dc = DateComponents()
                dc.year = y; dc.month = mo; dc.day = d; dc.hour = h; dc.minute = mi; dc.second = s
                if let date = Calendar.current.date(from: dc) { return date }
            }
        }
        exifDateLock.lock()
        defer { exifDateLock.unlock() }
        return exifDateFormatter.date(from: raw)
    }

    /// Fills what the file lacks from the project item (date and coordinates picked up by Photos).
    func merged(with item: PItem?) -> PhotoInfo {
        var p = self
        guard let item else { return p }
        if p.date == nil { p.date = item.date }
        if let film = item.film { p.film = film }
        if p.lat == nil || p.lon == nil { p.lat = item.lat; p.lon = item.lon }
        return p
    }
}

// MARK: - display values

/// The strings a template draws, after EXIF, hand-typed values and the show toggles are combined.
/// nil means "don't draw".
struct FrameFields: Hashable {
    var brand: BrandMark?
    var camera: String?
    var lens: String?
    var film: String?
    /// The photo's own film stock as written (PItem.film), for templates that caption each photo; nil when unknown.
    var ownFilm: String?
    var focal: String?
    var aperture: String?
    var shutter: String?
    var iso: String?
    var date: String?
    var dateShort: String?
    /// Seven-segment style "'25 9 28".
    var retroDate: String?
    var place: String?
    var gps: String?
    var frame: Int?
    /// The style's own line (自定义文字), when it has one and it is switched on.
    var custom: String?

    /// "28mm f/2.4 1/100 ISO200"
    var params: String? {
        let s = [focal, aperture, shutter, iso].compactMap { $0 }.joined(separator: "  ")
        return s.isEmpty ? nil : s
    }

    static func resolve(_ info: PhotoInfo, _ style: FrameStyle) -> FrameFields {
        let m = style.manual, show = style.show
        // Typed in, a fact wins over what the file says (a scan carries the scanner's name); left empty, the file's.
        func pick(_ exif: String?, _ hand: String) -> String? {
            let h = hand.trimmingCharacters(in: .whitespaces)
            if !h.isEmpty { return h }
            if let exif, !exif.isEmpty { return exif }
            return nil
        }
        var f = FrameFields()
        f.frame = info.frame
        let cameraExif = cameraName(make: info.make, model: info.model)
        let camera = pick(cameraExif, m.camera)
        if show.camera { f.camera = camera }
        if show.lens { f.lens = pick(info.lens, m.lens) }
        if show.film {
            let hand = m.film.trimmingCharacters(in: .whitespaces)
            let own = info.film?.trimmingCharacters(in: .whitespaces)
            let mine = style.photoFilm == true
            let film = mine ? hand : (own ?? hand)
            f.film = film.isEmpty ? nil : edgeText(film)
            if !mine, let own, !own.isEmpty { f.ownFilm = own }
        }
        if show.params {
            f.focal = pick(info.focal.map { "\(Int($0.rounded()))mm" }, normalized(m.focal, suffix: "mm"))
            f.aperture = pick(info.aperture.map { "f/" + fmtNumber($0) }, normalized(m.aperture, prefix: "f/"))
            f.shutter = pick(shutterText(info.shutter), normalizedShutter(m.shutter))
            f.iso = pick(info.iso.map { "ISO\($0)" }, normalized(m.iso, prefix: "ISO"))
        }
        if let d = info.date {
            Self.dateFormatLock.lock()
            if show.date {
                f.date = Self.fullDate.string(from: d)
                f.dateShort = Self.shortDate.string(from: d)
            }
            f.retroDate = Self.retroDate.string(from: d)
            Self.dateFormatLock.unlock()
        }
        if show.location { f.place = pick(info.place, m.location) }
        if show.gps, let la = info.lat, let lo = info.lon { f.gps = gpsText(la, lo) }
        let custom = style.custom.trimmingCharacters(in: .whitespacesAndNewlines)
        if show.custom, !custom.isEmpty { f.custom = custom }
        switch style.brand {
        case "none": f.brand = nil
        case "auto":
            let typed = m.camera.trimmingCharacters(in: .whitespaces)
            f.brand = typed.isEmpty ? (BrandMark.guess(info.make) ?? BrandMark.guess(camera) ?? BrandMark.guess(info.model)) : BrandMark.guess(typed)
        default: f.brand = BrandMark.byId(style.brand)
        }
        return f
    }

    private static let dateFormatLock = NSLock()
    private static let fullDate: DateFormatter = {
        let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX"); f.dateFormat = "yyyy.MM.dd HH:mm"; return f
    }()
    private static let shortDate: DateFormatter = {
        let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX"); f.dateFormat = "yyyy.MM.dd"; return f
    }()
    private static let retroDate: DateFormatter = {
        let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX"); f.dateFormat = "''yy M d"; return f
    }()

    /// "NIKON CORPORATION" + "NIKON Z 6_2" -> "NIKON Z 6_2"; "Apple" + "iPhone 16 Pro" -> "iPhone 16 Pro";
    /// "FUJIFILM" + "X-T5" -> "FUJIFILM X-T5".
    static func cameraName(make: String?, model: String?) -> String? {
        let model = model?.trimmingCharacters(in: .whitespaces) ?? ""
        var make = make?.trimmingCharacters(in: .whitespaces) ?? ""
        for junk in [" CORPORATION", " Corporation", " IMAGING CORP.", " Imaging Corp.", " COMPANY", ", Ltd.", " Co., Ltd."] {
            make = make.replacingOccurrences(of: junk, with: "")
        }
        if model.isEmpty { return make.isEmpty ? nil : make }
        if make.isEmpty || make.lowercased() == "apple" { return model }
        let first = make.split(separator: " ").first.map { $0.lowercased() } ?? ""
        if model.lowercased().contains(first) { return model }
        return make + " " + model
    }

    static func shutterText(_ s: Double?) -> String? {
        guard let s, s > 0 else { return nil }
        if s >= 1 { return fmtNumber(s) + "s" }
        return "1/\(Int((1 / s).rounded()))s"
    }

    private static func normalized(_ v: String, prefix: String = "", suffix: String = "") -> String {
        var t = v.trimmingCharacters(in: .whitespaces)
        guard !t.isEmpty else { return "" }
        if !prefix.isEmpty, !t.lowercased().hasPrefix(prefix.lowercased()) {
            if prefix == "f/", t.lowercased().hasPrefix("f") { t = String(t.dropFirst()) }
            t = prefix + t
        }
        if !suffix.isEmpty, !t.lowercased().hasSuffix(suffix) { t += suffix }
        return t
    }

    private static func normalizedShutter(_ v: String) -> String {
        let t = v.trimmingCharacters(in: .whitespaces)
        guard !t.isEmpty else { return "" }
        if t.hasSuffix("s") || t.hasSuffix("S") || t.hasSuffix("\"") { return t }
        // "125" is how people write 1/125; whole seconds are written "2s" or 2".
        if !t.contains("/"), let n = Int(t), n > 1 { return "1/\(n)s" }
        return t + "s"
    }

    /// 43°49'48"N 84°54'00"E
    static func gpsText(_ lat: Double, _ lon: Double) -> String {
        func dms(_ v: Double, _ pos: String, _ neg: String) -> String {
            let a = abs(v)
            let d = Int(a)
            let mFull = (a - Double(d)) * 60
            var m = Int(mFull)
            var s = Int(((mFull - Double(m)) * 60).rounded())
            var dd = d
            if s == 60 { s = 0; m += 1 }
            if m == 60 { m = 0; dd += 1 }
            return String(format: "%d°%02d'%02d\"%@", dd, m, s, v >= 0 ? pos : neg)
        }
        return dms(lat, "N", "S") + " " + dms(lon, "E", "W")
    }
}

// MARK: - cache

/// PhotoInfo per asset id, read once from the original file. Places come from Apple's reverse geocoder,
/// cached by rounded coordinate and asked one at a time (it throttles).
@MainActor
final class PhotoInfoCache {
    static let shared = PhotoInfoCache()
    private var infos: [String: PhotoInfo] = [:]
    private var places: [String: String] = [:]
    /// The names around each rounded coordinate, the closest first (`spots`).
    private var spotNames: [String: [String]] = [:]
    private var geocoding: Task<Void, Never>?

    func cached(_ id: String) -> PhotoInfo? {
        if let hit = infos[id] { return hit }
        if let remoteExif = RemoteMediaRegistry.shared.entry(for: id)?.meta?.exif { return remoteExif }
        return nil
    }

    func store(_ info: PhotoInfo, for id: String) { infos[id] = info }

    /// EXIF + the item's date and place. Reads the original data when not cached.
    func info(for item: PItem, library: PhotoLibrary, geocode: Bool = true) async -> PhotoInfo {
        var p: PhotoInfo
        if let hit = infos[item.id] {
            p = hit
        } else {
            p = await Self.load(id: item.id, library: library).merged(with: item)
            infos[item.id] = p
        }
        if geocode, p.place == nil, let la = p.lat, let lo = p.lon {
            p.place = await place(la, lo)
            infos[item.id] = p
        }
        return p
    }

    static func load(id: String, library: PhotoLibrary) async -> PhotoInfo {
        if let entry = RemoteMediaRegistry.shared.entry(for: id) {
            return entry.meta?.exif ?? PhotoInfo()
        }
        guard PhotoFiles.isFile(id) else { return await load(library.asset(id)) }
        guard let u = PhotoFiles.shared.url(for: id) else { return PhotoInfo() }
        return await Task.detached(priority: .userInitiated) { () -> PhotoInfo in
            guard let src = CGImageSourceCreateWithURL(u as CFURL, nil) else { return PhotoInfo() }
            var p = PhotoInfo.read(src)
            if p.date == nil { p.date = (try? u.resourceValues(forKeys: [.creationDateKey]))?.creationDate }
            return p
        }.value
    }

    nonisolated static func load(_ asset: PHAsset?) async -> PhotoInfo {
        guard let asset else { return PhotoInfo() }
        let options = PHImageRequestOptions()
        options.isNetworkAccessAllowed = true
        options.deliveryMode = .highQualityFormat
        options.version = .current
        let data: Data? = await withCheckedContinuation { cont in
            PHImageManager.default().requestImageDataAndOrientation(for: asset, options: options) { data, _, _, _ in
                cont.resume(returning: data)
            }
        }
        guard let data, let src = CGImageSourceCreateWithData(data as CFData, nil) else { return PhotoInfo() }
        var p = PhotoInfo.read(src)
        if p.date == nil { p.date = asset.creationDate }
        if p.lat == nil, let c = asset.location?.coordinate { p.lat = c.latitude; p.lon = c.longitude }
        return p
    }

    func place(_ lat: Double, _ lon: Double) async -> String? {
        let key = String(format: "%.2f,%.2f", lat, lon)
        if let hit = places[key] { return hit.isEmpty ? nil : hit }
        await lookUp(key, lat, lon) { self.places[key] != nil }
        let v = places[key] ?? ""
        return v.isEmpty ? nil : v
    }

    func spots(_ lat: Double, _ lon: Double) async -> [String] {
        let key = String(format: "%.2f,%.2f", lat, lon)
        if let hit = spotNames[key] { return hit }
        await lookUp(key, lat, lon) { self.spotNames[key] != nil }
        return spotNames[key] ?? []
    }

    /// Asks the geocoder about one rounded coordinate, one request at a time (each waits for the one before it), unless
    /// `known` says the answer came in meanwhile.
    private func lookUp(_ key: String, _ lat: Double, _ lon: Double, known: @escaping @MainActor () -> Bool) async {
        let previous = geocoding
        let task = Task { @MainActor in
            await previous?.value
            if known() { return }
            let loc = CLLocation(latitude: lat, longitude: lon)
            let pm = try? await CLGeocoder().reverseGeocodeLocation(loc, preferredLocale: Locale(identifier: "zh_CN")).first
            var name = ""
            var near: [String] = []
            if let pm {
                let country = pm.country ?? ""
                let area = (pm.areasOfInterest?.first ?? pm.locality ?? pm.subAdministrativeArea ?? pm.administrativeArea).map(Grouper.shortPlace) ?? ""
                name = [country, area].filter { !$0.isEmpty }.joined(separator: " ")
                // A street address is not a place one tags.
                let named = pm.name.flatMap { $0.contains(where: \.isNumber) ? nil : $0 }
                for n in (pm.areasOfInterest ?? []) + [named, pm.subLocality, pm.locality, pm.subAdministrativeArea].compactMap({ $0 }) {
                    let t = n.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !t.isEmpty, t != country, !near.contains(t) { near.append(t) }
                }
            }
            if self.places[key] == nil { self.places[key] = name }
            self.spotNames[key] = near
        }
        geocoding = task
        await task.value
    }
}

extension PhotoSource {
    /// Like `load`, plus the full PhotoInfo (date, GPS) from the same read of the original.
    static func loadWithInfo(_ asset: PHAsset, maxPixel: Int = 3072) async -> (SourcePhoto, PhotoInfo)? {
        let options = PHImageRequestOptions()
        options.isNetworkAccessAllowed = true
        options.deliveryMode = .highQualityFormat
        options.version = .current
        let data: Data? = await withCheckedContinuation { cont in
            PHImageManager.default().requestImageDataAndOrientation(for: asset, options: options) { data, _, _, _ in
                cont.resume(returning: data)
            }
        }
        guard let data, let src = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        let opts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixel,
            kCGImageSourceShouldCacheImmediately: true,
        ]
        guard let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) else { return nil }
        var info = PhotoInfo.read(src)
        if info.date == nil { info.date = asset.creationDate }
        if info.lat == nil, let c = asset.location?.coordinate { info.lat = c.latitude; info.lon = c.longitude }
        var facts = PhotoFacts()
        facts.make = info.make
        facts.model = info.model
        facts.lens = info.lens
        facts.f = info.aperture
        facts.s = info.shutter
        facts.iso = info.iso.map(Double.init)
        facts.focal = info.focal
        return (SourcePhoto(image: cg, facts: facts), info)
    }
}

extension PhotoInfo {
    /// What a decoded file said about its camera (no date or place): for renders without cached info.
    init(facts f: PhotoFacts) {
        self.init()
        make = f.make
        model = f.model
        lens = f.lens
        focal = f.focal
        aperture = f.f
        shutter = f.s
        iso = f.iso.map { Int($0) }
    }
}
