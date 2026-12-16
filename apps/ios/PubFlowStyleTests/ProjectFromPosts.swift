@testable import PubFlow

extension Project {
    init(name: String, items: [PItem] = [], collections: [PCollection] = [], posts: [Post]) {
        self.init(name: name, items: items, collections: collections, drafts: posts.map(DraftMigration.alone))
    }
}
