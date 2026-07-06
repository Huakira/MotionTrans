import Foundation
import Photos
import UniformTypeIdentifiers

struct PhotosImporter {
    var albumTitle: String?

    func importPhoto(imageURL: URL) throws {
        try ensureAuthorized()

        var result: Result<Bool, Error>?
        let importSema = DispatchSemaphore(value: 0)
        PHPhotoLibrary.shared().performChanges({
            let request = PHAssetCreationRequest.forAsset()
            let options = PHAssetResourceCreationOptions()
            options.uniformTypeIdentifier = UTType(filenameExtension: imageURL.pathExtension)?.identifier
            request.addResource(with: .photo, fileURL: imageURL, options: options)
            addPlaceholder(request.placeholderForCreatedAsset, toAlbum: albumTitle)
        }, completionHandler: { ok, error in
            if let error {
                result = .failure(error)
            } else {
                result = .success(ok)
            }
            importSema.signal()
        })
        importSema.wait()

        switch result {
        case .success(true):
            return
        case .success(false):
            throw AppError.message("Photos still image import failed")
        case .failure(let error):
            throw error
        case .none:
            throw AppError.message("Photos still image import did not return a result")
        }
    }

    func importLivePhoto(imageURL: URL, movieURL: URL) throws {
        try ensureAuthorized()

        var result: Result<Bool, Error>?
        let importSema = DispatchSemaphore(value: 0)
        PHPhotoLibrary.shared().performChanges({
            let request = PHAssetCreationRequest.forAsset()
            let movieOptions = PHAssetResourceCreationOptions()
            movieOptions.uniformTypeIdentifier = "com.apple.quicktime-movie"
            let imageOptions = PHAssetResourceCreationOptions()
            imageOptions.uniformTypeIdentifier = UTType(filenameExtension: imageURL.pathExtension)?.identifier
            request.addResource(with: .pairedVideo, fileURL: movieURL, options: movieOptions)
            request.addResource(with: .photo, fileURL: imageURL, options: imageOptions)
            addPlaceholder(request.placeholderForCreatedAsset, toAlbum: albumTitle)
        }, completionHandler: { ok, error in
            if let error {
                result = .failure(error)
            } else {
                result = .success(ok)
            }
            importSema.signal()
        })
        importSema.wait()

        switch result {
        case .success(true):
            return
        case .success(false):
            throw AppError.message("Photos Live Photo import failed")
        case .failure(let error):
            throw error
        case .none:
            throw AppError.message("Photos Live Photo import did not return a result")
        }
    }

    func importVideo(videoURL: URL) throws {
        try ensureAuthorized()

        var result: Result<Bool, Error>?
        let importSema = DispatchSemaphore(value: 0)
        PHPhotoLibrary.shared().performChanges({
            let request = PHAssetCreationRequest.forAsset()
            request.addResource(with: .video, fileURL: videoURL, options: nil)
            addPlaceholder(request.placeholderForCreatedAsset, toAlbum: albumTitle)
        }, completionHandler: { ok, error in
            if let error {
                result = .failure(error)
            } else {
                result = .success(ok)
            }
            importSema.signal()
        })
        importSema.wait()

        switch result {
        case .success(true):
            return
        case .success(false):
            throw AppError.message("Photos video import failed")
        case .failure(let error):
            throw error
        case .none:
            throw AppError.message("Photos video import did not return a result")
        }
    }

    private func ensureAuthorized() throws {
        try PhotosImporter.authorize()
    }

    static func authorize() throws {
        let sema = DispatchSemaphore(value: 0)
        var authorized = false
        PHPhotoLibrary.requestAuthorization(for: .readWrite) { status in
            authorized = status == .authorized || status == .limited
            sema.signal()
        }
        sema.wait()
        guard authorized else { throw AppError.message("Photos permission was not granted") }
    }

    // 在已有相册里找出 "<base>_N" 的最大 N，返回下一个可用的 "<base>_(N+1)"。
    // 每次导入批次独占一个相册，避免同一天多次导入混在一起。需先获得授权。
    static func nextIndexedAlbumName(base: String) throws -> String {
        try authorize()
        let prefix = base + "_"
        var maxIndex = 0
        let fetch = PHAssetCollection.fetchAssetCollections(with: .album, subtype: .albumRegular, options: nil)
        fetch.enumerateObjects { collection, _, _ in
            guard let title = collection.localizedTitle, title.hasPrefix(prefix) else { return }
            if let n = Int(title.dropFirst(prefix.count)) { maxIndex = max(maxIndex, n) }
        }
        return "\(base)_\(maxIndex + 1)"
    }
}

private func addPlaceholder(_ placeholder: PHObjectPlaceholder?, toAlbum albumTitle: String?) {
    guard let placeholder,
          let title = albumTitle?.trimmingCharacters(in: .whitespacesAndNewlines),
          !title.isEmpty else {
        return
    }

    let albumRequest: PHAssetCollectionChangeRequest?
    let fetch = PHAssetCollection.fetchAssetCollections(with: .album, subtype: .albumRegular, options: nil)
    var existing: PHAssetCollection?
    fetch.enumerateObjects { collection, _, stop in
        if collection.localizedTitle == title {
            existing = collection
            stop.pointee = true
        }
    }
    if let existing {
        albumRequest = PHAssetCollectionChangeRequest(for: existing)
    } else {
        albumRequest = PHAssetCollectionChangeRequest.creationRequestForAssetCollection(withTitle: title)
    }
    albumRequest?.addAssets([placeholder] as NSArray)
}
