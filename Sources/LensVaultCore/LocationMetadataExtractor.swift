import AVFoundation
import Foundation
import ImageIO

public struct GeoCoordinate: Equatable, Sendable {
    public let latitude: Double
    public let longitude: Double

    public init(latitude: Double, longitude: Double) {
        self.latitude = latitude
        self.longitude = longitude
    }
}

/// Extracts GPS coordinates from image EXIF metadata or ISO 6709 video metadata.
public enum LocationMetadataExtractor {
    public static func extractCoordinates(from url: URL) -> GeoCoordinate? {
        if let imageCoord = extractImageEXIFCoordinates(from: url) {
            return imageCoord
        }
        return nil
    }

    public static func extractImageEXIFCoordinates(from url: URL) -> GeoCoordinate? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let gps = props[kCGImagePropertyGPSDictionary] as? [CFString: Any],
              var lat = gps[kCGImagePropertyGPSLatitude] as? Double,
              var lon = gps[kCGImagePropertyGPSLongitude] as? Double else {
            return nil
        }

        if let latRef = gps[kCGImagePropertyGPSLatitudeRef] as? String, latRef.uppercased() == "S" {
            lat = -abs(lat)
        }
        if let lonRef = gps[kCGImagePropertyGPSLongitudeRef] as? String, lonRef.uppercased() == "W" {
            lon = -abs(lon)
        }

        guard (-90.0...90.0).contains(lat), (-180.0...180.0).contains(lon) else {
            return nil
        }
        return GeoCoordinate(latitude: lat, longitude: lon)
    }

    /// Parses an ISO 6709 coordinate string such as "+28.4595+077.0266/" used in MOV/MP4 metadata.
    public static func parseISO6709(_ raw: String) -> GeoCoordinate? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "/", with: "")
        guard trimmed.count >= 4 else { return nil }

        var parts: [String] = []
        var current = ""
        for ch in trimmed {
            if (ch == "+" || ch == "-") && !current.isEmpty {
                parts.append(current)
                current = String(ch)
            } else {
                current.append(ch)
            }
        }
        if !current.isEmpty { parts.append(current) }

        guard parts.count >= 2,
              let lat = Double(parts[0]),
              let lon = Double(parts[1]),
              (-90.0...90.0).contains(lat),
              (-180.0...180.0).contains(lon) else {
            return nil
        }
        return GeoCoordinate(latitude: lat, longitude: lon)
    }
}
