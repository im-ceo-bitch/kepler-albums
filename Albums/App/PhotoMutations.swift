import Foundation
import Photos

enum LibraryWriteError: LocalizedError, Equatable {
    case permission, stale, readOnly, busy, failure

    var errorDescription: String? {
        switch self {
        case .permission:
            return L("Check Photos access in Settings.", "Проверьте доступ к «Фото» в настройках.")
        case .stale:
            return L("The selection changed. Select the items again.",
                     "Состав медиатеки изменился. Выберите объекты заново.")
        case .readOnly:
            return L("Photos can’t change some of these items. Deselect them and try again.",
                     "«Фото» не разрешает изменить некоторые объекты. Снимите с них выделение и повторите попытку.")
        case .busy:
            return L("Another change is in progress.", "Дождитесь завершения предыдущего действия.")
        case .failure:
            return L("Photos couldn’t save the change. Try again.",
                     "Не удалось сохранить изменение в «Фото». Попробуйте ещё раз.")
        }
    }
}

/// A selection always refers to asset identities, never offsets in a refreshed grid.
/// Resolve again immediately before the write. A mixed/unavailable selection must
/// fail as a unit rather than silently deleting a subset.
enum PhotoMutations {
    enum Action: Sendable {
        case delete
        case favorite(Bool)

        var operation: PHAssetEditOperation {
            switch self {
            case .delete: return .delete
            case .favorite: return .properties
            }
        }
    }

    static func identifiers(_ items: [MediaItem]) throws -> [String] {
        guard !items.isEmpty else { throw LibraryWriteError.stale }
        var result = [String]()
        var seen = Set<String>()
        for item in items {
            guard case .photos(let asset) = item.origin, !asset.isHidden,
                  item.id == "photos:" + asset.localIdentifier else { throw LibraryWriteError.stale }
            if seen.insert(asset.localIdentifier).inserted { result.append(asset.localIdentifier) }
        }
        return result
    }

    static func cancelled(_ error: Error) -> Bool {
        let e = error as NSError
        return (e.domain == PHPhotosErrorDomain && e.code == PHPhotosError.Code.userCancelled.rawValue)
            || (e.domain == NSCocoaErrorDomain && e.code == NSUserCancelledError)
            || error is CancellationError
    }

    static func perform(_ action: Action, items: [MediaItem]) async throws -> Bool {
        let access = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        guard access == .authorized || access == .limited else { throw LibraryWriteError.permission }
        let ids = try identifiers(items)
        let options = PHFetchOptions()
        options.includeHiddenAssets = false
        options.includeAllBurstAssets = true
        options.includeAssetSourceTypes = [.typeUserLibrary, .typeiTunesSynced, .typeCloudShared]
        let assets = PHAsset.fetchAssets(withLocalIdentifiers: ids, options: options)
        guard assets.count == ids.count else { throw LibraryWriteError.stale }
        for index in 0..<assets.count {
            let asset = assets.object(at: index)
            guard !asset.isHidden else { throw LibraryWriteError.stale }
            guard asset.canPerform(action.operation) else { throw LibraryWriteError.readOnly }
        }
        try Task.checkCancellation()
        guard PHPhotoLibrary.authorizationStatus(for: .readWrite) == access else {
            throw LibraryWriteError.permission
        }
        do {
            try await PHPhotoLibrary.shared().performChanges {
                switch action {
                case .delete:
                    PHAssetChangeRequest.deleteAssets(assets)
                case .favorite(let value):
                    for index in 0..<assets.count {
                        let asset = assets.object(at: index)
                        if asset.isFavorite != value {
                            PHAssetChangeRequest(for: asset).isFavorite = value
                        }
                    }
                }
            }
            return true
        } catch {
            if cancelled(error) { return false }
            throw LibraryWriteError.failure
        }
    }
}
