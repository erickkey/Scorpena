import Foundation
import CryptoKit

extension DiagnosticReporter {
    /// Keep local identities out of the report. An incident is one crash, the
    /// signature groups repeated crashes at the same site in the same version.
    struct Crash {
        let incident: String
        let signature: String
        let details: String

        init(id: String?, data: Data, version: String, details: String, group: String? = nil) {
            func digest(_ input: Data) -> String {
                Data(SHA256.hash(data: input)).base64EncodedString()
            }
            incident = digest(id.flatMap { $0.isEmpty ? nil : Data($0.lowercased().utf8) } ?? data)
            let stable = (group ?? details).replacingOccurrences(of: #"(?i)\b0x[0-9a-f]+\b"#,
                                                               with: "<address>", options: .regularExpression)
            signature = digest(Data("\(version)\n\(stable)".utf8))
            self.details = details
        }

        /// Paths, diagnostic text, absolute PCs and the order of loaded images vary
        /// between launches. Relative instruction offsets stay fixed for a build.
        static func group(for body: [String: Any]) -> String? {
            let exception = body["exception"] as? [String: Any]
            let termination = body["termination"] as? [String: Any]
            let reason = [exception?["type"], exception?["signal"], termination?["namespace"],
                          termination?["code"]].compactMap { $0.map { String(describing: $0) } }
            guard let threads = body["threads"] as? [[String: Any]] else { return nil }
            let index = body["faultingThread"] as? Int ?? threads.firstIndex { $0["triggered"] as? Bool == true }
            guard let index, threads.indices.contains(index),
                  let frames = threads[index]["frames"] as? [[String: Any]] else { return nil }
            let images = (body["usedImages"] as? [[String: Any]]) ?? []
            var sites = [String]()
            var fallback = [String]()
            for frame in frames {
                guard let image = frame["imageIndex"] as? Int, images.indices.contains(image),
                      let name = images[image]["name"] as? String else { continue }
                let offset = (frame["imageOffset"] as? Int).map { "+\($0)" }
                let symbol = (frame["symbol"] as? String).map {
                    $0 + ((frame["symbolLocation"] as? Int).map { "+\($0)" } ?? "")
                }
                guard let location = offset ?? symbol else { continue }
                if name == releaseExecutable {
                    sites.append(name + location)
                    if sites.count == 3 { break }
                } else if fallback.count < 4 {
                    fallback.append(name + location)
                }
            }
            if sites.isEmpty { sites = fallback }
            return sites.isEmpty ? nil : (reason + sites).joined(separator: "\n")
        }
    }

    /// Local lookup only. The PID and the path of a crash log never go into the message.
    struct ReleaseLaunch: Codable {
        let pid: Int
        let since: TimeInterval
        let version: String

        func newestCrash(in directory: URL) -> Crash? {
            guard pid > 0, since > 0, !version.isEmpty else { return nil }
            let keys: Set<URLResourceKey> = [.contentModificationDateKey, .isRegularFileKey, .isSymbolicLinkKey]
            guard let files = try? FileManager.default.contentsOfDirectory(
                at: directory, includingPropertiesForKeys: Array(keys), options: .skipsHiddenFiles
            ) else { return nil }
            let candidates = files.compactMap { url -> (URL, Date)? in
                let stem = url.deletingPathExtension().lastPathComponent
                guard url.pathExtension == "ips" || url.pathExtension == "crash",
                      stem == releaseExecutable || stem.hasPrefix(releaseExecutable + "-") || stem.hasPrefix(releaseExecutable + "_"),
                      let values = try? url.resourceValues(forKeys: keys),
                      values.isRegularFile == true, values.isSymbolicLink == false,
                      let date = values.contentModificationDate, date.timeIntervalSince1970 > since
                else { return nil }
                return (url, date)
            }
            // A newer incident for a different build must not hide our own crash.
            for (url, _) in candidates.sorted(by: { $0.1 > $1.1 }) {
                if let crash = verifiedCrash(at: url) { return crash }
            }
            return nil
        }

        private func verifiedCrash(at url: URL) -> Crash? {
            guard let data = try? Data(contentsOf: url) else { return nil }
            if url.pathExtension == "crash" { return legacySummary(data) }

            // Apple IPS reports have a one-line metadata object followed by the report.
            guard let newline = data.firstIndex(of: 10),
                  let header = try? JSONSerialization.jsonObject(with: data[..<newline]) as? [String: Any],
                  header["bug_type"] as? String == "309",
                  let body = try? JSONSerialization.jsonObject(with: data[(newline + 1)...]) as? [String: Any],
                  body["procName"] as? String == releaseExecutable,
                  body["pid"] as? Int == pid
            else { return nil }
            let info = body["bundleInfo"] as? [String: Any]
            let ids = [header["bundleID"], info?["CFBundleIdentifier"]].compactMap { $0 }
            guard !ids.isEmpty, ids.allSatisfy({ $0 as? String == releaseID }) else { return nil }
            let versions = [header["app_version"], info?["CFBundleShortVersionString"]].compactMap { $0 }
            guard versions.allSatisfy({ $0 as? String == version }) else { return nil }
            if let path = body["procPath"] as? String, (path as NSString).lastPathComponent != releaseExecutable {
                return nil
            }
            guard let details = crashSummary(body) else { return nil }
            return Crash(id: header["incident_id"] as? String ?? body["incident"] as? String,
                         data: data, version: version, details: details, group: Crash.group(for: body))
        }

        private func legacySummary(_ data: Data) -> Crash? {
            guard let text = String(data: data, encoding: .utf8) else { return nil }
            var fields: [String: String] = [:]
            for line in text.split(whereSeparator: \.isNewline).prefix(50) {
                let pair = line.split(separator: ":", maxSplits: 1)
                guard pair.count == 2 else { continue }
                let key = String(pair[0])
                if fields[key] == nil { fields[key] = pair[1].trimmingCharacters(in: .whitespaces) }
            }
            guard fields["Process"] == "\(releaseExecutable) [\(pid)]",
                  fields["Identifier"] == releaseID else { return nil }
            if let value = fields["Version"], value.split(separator: " ").first.map(String.init) != version {
                return nil
            }
            let details = fields["Exception Type"].map { "Исключение: \($0.prefix(120))" }
                ?? "(отчёт о падении есть, но разобрать его не удалось)"
            let stack = text.range(of: #"(?m)^Thread \d+ Crashed:.*$"#, options: .regularExpression)
                .map { text[$0.upperBound...].split(whereSeparator: \.isNewline)
                    .prefix { $0.first?.isNumber == true }.prefix(10)
                    .map { $0.split(whereSeparator: \.isWhitespace).joined(separator: " ") }.joined(separator: "\n") }
            return Crash(id: fields["Incident Identifier"], data: data, version: version,
                         details: details, group: details + "\n" + (stack ?? ""))
        }
    }
}
