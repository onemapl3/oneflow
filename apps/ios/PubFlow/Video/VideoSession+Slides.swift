import Foundation

extension VideoSession {
    /// The slides as the video shows them.
    var slides: [VideoSlide] { edit.slides(from: source.ids) }

    var hasDraftStyle: Bool { source.styles.values.contains { $0.addsSomething } }


    func slide(_ id: String) -> VideoSlide? { slides.first { $0.id == id } }

    /// Changes the slides (made from the draft's photos first when the video has none of its own).
    func changeSlides(_ apply: (inout [VideoSlide]) -> Void) {
        let ids = source.ids
        change { e in
            var s = e.slides(from: ids)
            apply(&s)
            e.slides = s
            e.skip = nil
            e.photoSeconds = nil
        }
    }

    func updateSlide(_ id: String, _ apply: (inout VideoSlide) -> Void) {
        changeSlides { s in
            guard let k = s.firstIndex(where: { $0.id == id }) else { return }
            apply(&s[k])
        }
    }

    /// Photos `photos` added after slide `after` (nil: at the end), each a slide of its own. A new video with no 画幅
    /// picked by hand takes the direction of all its photos again.
    func addPhotos(_ photos: [String], after: String?, ratios: [String: Double]) {
        guard !photos.isEmpty else { return }
        let ids = source.ids
        change { e in
            var s = e.slides(from: ids)
            let new = photos.map { VideoSlide(photo: $0) }
            let at = after.flatMap { a in s.firstIndex { $0.id == a }.map { $0 + 1 } } ?? s.count
            s.insert(contentsOf: new, at: min(at, s.count))
            e.slides = s
            e.skip = nil
            e.photoSeconds = nil
            if e.aspectPicked != true {
                e.aspect = VideoAspect.forPhotos(s.compactMap { ratios[$0.photo] })
            }
        }
        // New photos into the draft at once, even while the editor holds its settings: the session learns their
        // edits and thumbnails from the draft (`update(source:)`).
        saveNow()
    }

    func removeSlide(_ id: String) {
        changeSlides { $0.removeAll { $0.id == id } }
    }

    func moveSlides(from: IndexSet, to: Int) {
        changeSlides { $0.move(fromOffsets: from, toOffset: to) }
    }

    func removeSlides(at offsets: IndexSet) {
        changeSlides { $0.remove(atOffsets: offsets) }
    }

    /// 画幅 picked by hand: photos added later do not change it.
    func setAspect(_ a: VideoAspect) {
        change { e in
            e.aspect = a
            e.aspectPicked = true
        }
    }

    /// Slide `id`'s framing changed; back to none when it is the plain one.
    func frame(_ id: String, _ apply: (inout SlideFrame) -> Void) {
        updateSlide(id) { s in
            var f = s.frame ?? SlideFrame()
            apply(&f)
            s.frame = f.isIdentity ? nil : f
        }
    }
}
