import Foundation
import ImageIO
import CryptoKit
import UniformTypeIdentifiers

// Downsample only static images in read-only views. Original bytes remain
// available to the editor, exports, and animated formats.
enum MediaPreviews {
    static let cache: NSCache<NSString,NSData> = {
        let c = NSCache<NSString,NSData>()
        c.totalCostLimit = 32 * 1024 * 1024
        c.countLimit = 64
        return c
    }()
    static let queue: OperationQueue = {
        let q = OperationQueue()
        q.maxConcurrentOperationCount = 2
        q.qualityOfService = .userInitiated
        return q
    }()
    static func preview(_ data: Data, mime: String) -> (Data,String) {
        guard mime == "image/jpeg" || mime == "image/png",
              let source = CGImageSourceCreateWithData(data as CFData,[kCGImageSourceShouldCache:false] as CFDictionary),
              CGImageSourceGetCount(source) == 1,
              let meta = CGImageSourceCopyPropertiesAtIndex(source,0,nil) as? [CFString:Any],
              let width = meta[kCGImagePropertyPixelWidth] as? Int, let height = meta[kCGImagePropertyPixelHeight] as? Int,
              max(width,height) > 2048 else { return (data,mime) }
        let key = Data(SHA256.hash(data:data)).base64EncodedString() as NSString
        if let bytes = cache.object(forKey:key) { return (bytes as Data,mime) }
        let options: [CFString:Any] = [kCGImageSourceCreateThumbnailFromImageAlways:true,
                                      kCGImageSourceCreateThumbnailWithTransform:true,
                                      kCGImageSourceThumbnailMaxPixelSize:2048]
        let out = NSMutableData()
        let type = mime == "image/jpeg" ? UTType.jpeg : UTType.png
        guard let image = CGImageSourceCreateThumbnailAtIndex(source,0,options as CFDictionary),
              let destination = CGImageDestinationCreateWithData(out,type.identifier as CFString,1,nil) else { return (data,mime) }
        CGImageDestinationAddImage(destination,image,nil)
        guard CGImageDestinationFinalize(destination) else { return (data,mime) }
        cache.setObject(out,forKey:key,cost:out.length)
        return (out as Data,mime)
    }
}
