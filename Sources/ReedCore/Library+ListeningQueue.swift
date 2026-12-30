import Foundation

extension Library {
    private var listeningQueueURL: URL { storage.root.appendingPathComponent("ListeningQueue.json") }

    func restoreListeningQueue() {
        guard let ids = Self.restore([UUID].self, from: listeningQueueURL) else { return }
        var byID = Dictionary(uniqueKeysWithValues: articles.map { ($0.id, $0) })
        listeningQueue = ids.compactMap { byID.removeValue(forKey: $0) }
    }

    /// Append once, or give an explicit position for Play Next and undo.
    public func enqueue(_ article: Article, at index: Int? = nil) {
        guard article.membership.isSaved, article.contentVersion != nil, articles.contains(article) else { return }
        if let old = listeningQueue.firstIndex(of: article) {
            guard index != nil else { return }
            listeningQueue.remove(at: old)
        }
        listeningQueue.insert(article, at: min(max(0, index ?? listeningQueue.count), listeningQueue.count))
        saveListeningQueue()
    }

    public func removeFromListeningQueue(_ article: Article) {
        guard let index = listeningQueue.firstIndex(of: article) else { return }
        listeningQueue.remove(at: index)
        saveListeningQueue()
    }

    public func moveInListeningQueue(from offsets: IndexSet, to destination: Int) {
        listeningQueue.moveItems(from: offsets, to: destination)
        saveListeningQueue()
    }

    public func clearListeningQueue() {
        listeningQueue.removeAll()
        saveListeningQueue()
    }

    private func saveListeningQueue() {
        do { try JSONEncoder().encode(listeningQueue.map(\.id)).write(to: listeningQueueURL, options: .atomic) }
        catch { errorMessage = error.localizedDescription }
    }
}
