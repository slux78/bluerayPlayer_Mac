import Foundation

public enum DiscDetector {
    /// Scans `/Volumes` for mounted Blu-ray optical discs or mounted Blu-ray ISO volumes (containing a `BDMV` directory).
    public static func detectMountedBlurayDiscs() -> [DetectedOpticalDisc] {
        let fm = FileManager.default
        let volumesURL = URL(fileURLWithPath: "/Volumes")
        guard let entries = try? fm.contentsOfDirectory(
            at: volumesURL,
            includingPropertiesForKeys: [.isDirectoryKey, .volumeNameKey],
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }

        var discs: [DetectedOpticalDisc] = []
        for entry in entries {
            let bdmv = entry.appendingPathComponent("BDMV")
            var isDir: ObjCBool = false
            if fm.fileExists(atPath: bdmv.path, isDirectory: &isDir), isDir.boolValue {
                discs.append(DetectedOpticalDisc(
                    path: entry.path,
                    volumeName: entry.lastPathComponent,
                    isISO: false
                ))
            }
        }
        return discs
    }

    /// Determines whether a user-selected path represents a Blu-ray source (disc root, BDMV folder, or .iso).
    public static func isBlurayPath(_ path: String) -> Bool {
        let url = URL(fileURLWithPath: path)
        if url.pathExtension.lowercased() == "iso" {
            return true
        }
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: path, isDirectory: &isDir), isDir.boolValue else {
            return false
        }
        if url.lastPathComponent.uppercased() == "BDMV" {
            return true
        }
        let bdmv = url.appendingPathComponent("BDMV")
        var bdmvIsDir: ObjCBool = false
        return fm.fileExists(atPath: bdmv.path, isDirectory: &bdmvIsDir) && bdmvIsDir.boolValue
    }

    /// Normalizes a path so if the user picked the inner `BDMV` folder, we pass its parent directory to `libbluray`.
    public static func normalizedBlurayRootPath(_ path: String) -> String {
        let url = URL(fileURLWithPath: path)
        if url.lastPathComponent.uppercased() == "BDMV" {
            return url.deletingLastPathComponent().path
        }
        return path
    }
}
