import Foundation

/// Runs `system_profiler -json` for one data type. A protocol so the parser
/// can be fed fixture JSON in tests and so a section can be captured without
/// spawning anything.
public protocol SystemProfilerRunning: Sendable {
    /// The items under the data type's key, nil when the tool failed, timed
    /// out, or produced nothing parseable.
    func items(for dataType: String) -> [[String: Any]]?
}

/// The real thing: `/usr/sbin/system_profiler -json -timeout N <type>`, one
/// process per data type so the slow reporters (Bluetooth, displays, the
/// storage walk) run side by side and a hung one cannot hold up the rest.
public struct SystemProfilerRunner: SystemProfilerRunning {
    public var timeoutSeconds: Int

    public init(timeoutSeconds: Int = 25) {
        self.timeoutSeconds = timeoutSeconds
    }

    public func items(for dataType: String) -> [[String: Any]]? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/sbin/system_profiler")
        process.arguments = ["-json", "-timeout", "\(timeoutSeconds)", dataType]
        process.qualityOfService = .utility
        let stdout = Pipe()
        process.standardOutput = stdout
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
        } catch {
            return nil
        }
        // Drain before waiting: a full pipe would block the child forever.
        let data = stdout.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return Self.parse(data, dataType: dataType)
    }

    public static func parse(_ data: Data, dataType: String) -> [[String: Any]]? {
        guard
            let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            let items = root[dataType] as? [[String: Any]]
        else { return nil }
        return items
    }
}

/// Converts `system_profiler` items into explorer nodes. The JSON is a
/// generic tree: every item has a `_name`, scalar keys become properties,
/// `_items` and other arrays of records become children, and nested records
/// (a volume's `physical_drive`, a service's `IPv4` block) become grouped
/// properties of the same node so they read in place and search with it.
public enum SystemProfilerNodes {
    /// Keys whose value, when present, makes a good subtitle, in preference
    /// order.
    static let subtitleKeys: [String] = [
        "sppci_model", "device_model", "spdisplays_display_type", "_spdisplays_resolution",
        "USBDeviceKeyVendorName", "controller_chipset", "device_minorType",
        "coreaudio_device_manufacturer", "spcamera_model-id", "medium_type", "file_system",
        "hardware", "spethernet_product_name", "device_name_key", "chip_type", "os_version",
        "dimm_type", "size", "physical_memory", "sppower_ac_charger_watts", "ibridge_secure_boot",
        "se_os_version", "controller_transport", "coreaudio_device_transport", "f_manufacturer",
        "spnetworkvolume_mntfromname", "uri", "spcardreader_vendor-id", "Driver",
    ]

    /// Raw keys that are the item's identity or structure, never properties.
    static let structuralKeys: Set<String> = ["_name", "_items", "_properties"]

    public static func nodes(
        from items: [[String: Any]], parentID: String, dataType: String, systemImage: String
    ) -> [HardwareNode] {
        items.enumerated().map { index, item in
            node(
                from: item,
                // A volume goes by its disk, not its place in the list, so a
                // page stays on the same one when another disk mounts.
                id: "\(parentID)/\(dataType)/"
                    + ((dataType == "SPStorageDataType" ? item["bsd_name"] as? String : nil)
                        ?? "\(index)"),
                dataType: dataType, systemImage: systemImage,
                fallbackTitle: (items.count == 1 ? soleTitles[dataType].map { t($0) } : nil)
                    ?? t("Item %@", "\(index + 1)"))
        }
    }

    /// What a data type's only item is, when macOS gives it no name.
    static let soleTitles: [String: String] = [
        "SPMemoryDataType": "Memory chips", "SPBluetoothDataType": "Bluetooth controller",
        "SPiBridgeDataType": "Startup security", "SPSecureElementDataType": "Secure Element",
    ]

    /// The volumes a person uses before the ones macOS mounts for itself, and
    /// connected network services before idle ones. Otherwise as reported.
    /// The startup volumes also gain the space macOS can clear when it needs
    /// to, the figure the overview and the alerts use.
    static func ordered(
        _ items: [[String: Any]], dataType: String, startupUsableBytes: UInt64? = nil
    ) -> [[String: Any]] {
        func rank(_ item: [String: Any]) -> Int {
            switch dataType {
            case "SPStorageDataType":
                let mount = item["mount_point"] as? String ?? ""
                if mount == "/" { return 0 }
                if mount.hasPrefix("/Volumes/") { return 1 }
                return mount == "/System/Volumes/Data" ? 2 : 3
            case "SPNetworkDataType": return isConnected(item) ? 0 : 1
            default: return 0
            }
        }
        return items.enumerated().sorted {
            (rank($0.element), $0.offset) < (rank($1.element), $1.offset)
        }.map { _, item in
            guard let startupUsableBytes, let mount = item["mount_point"] as? String,
                ["/", "/System/Volumes/Data"].contains(mount)
            else { return item }
            var item = item
            item[usableKey] = NSNumber(value: startupUsableBytes)
            return item
        }
    }

    static let usableKey = "usable_space_in_bytes"

    /// A network service with an address it was given, not one it made up.
    private static func isConnected(_ item: [String: Any]) -> Bool {
        func addresses(_ key: String) -> [String] {
            (item[key] as? [String: Any])?["Addresses"] as? [String] ?? []
        }
        let v4 = addresses("IPv4") + (item["ip_address"] as? [String] ?? [])
        return v4.contains { !$0.hasPrefix("169.254.") }
            || addresses("IPv6").contains { !$0.lowercased().hasPrefix("fe80") }
    }

    public static func node(
        from item: [String: Any], id: String, dataType: String, systemImage: String,
        fallbackTitle: String
    ) -> HardwareNode {
        var node = HardwareNode(id: id, title: fallbackTitle, systemImage: systemImage)
        if let name = item["_name"] as? String, !name.isEmpty {
            node.title = HardwareLabel.title(forName: name)
        }
        if let itemsRaw = item["_items"] as? [[String: Any]] {
            node.children += itemsRaw.enumerated().map { index, child in
                self.node(
                    from: child, id: "\(id)/\(index)", dataType: dataType, systemImage: systemImage,
                    fallbackTitle: t("Item %@", "\(index + 1)"))
            }
        }
        var childOffset = node.children.count
        for key in sortedKeys(of: item) where !structuralKeys.contains(key) {
            let value = item[key]
            let label = HardwareLabel.label(forKey: key == dataType ? key : key)
            switch value {
            case let record as [String: Any]:
                add(
                    record: record, label: label, key: key, to: &node, childIDBase: id,
                    childOffset: &childOffset, dataType: dataType, systemImage: systemImage)
            case let records as [[String: Any]]:
                node.children += children(
                    from: records, label: label, idBase: "\(id)/\(childOffset)", dataType: dataType,
                    systemImage: systemImage)
                childOffset += 1
            default:
                if let value, let text = HardwareLabel.value(value, key: key) {
                    node.properties.append(HardwareProperty(label, text))
                }
            }
        }
        node.subtitle = subtitle(for: item, dataType: dataType)
        return node
    }

    /// A nested record becomes a group of properties; any arrays of records
    /// inside it become children titled after it.
    private static func add(
        record: [String: Any], label: String, key: String, to node: inout HardwareNode,
        childIDBase: String, childOffset: inout Int, dataType: String, systemImage: String
    ) {
        for innerKey in sortedKeys(of: record) where !structuralKeys.contains(innerKey) {
            let innerValue = record[innerKey]
            let innerLabel = HardwareLabel.label(forKey: innerKey)
            switch innerValue {
            case let nested as [String: Any]:
                // Two levels deep (a charger's details inside the power block):
                // flatten with a combined group name.
                var scratch = HardwareNode(id: "", title: "", systemImage: systemImage)
                var scratchOffset = 0
                add(
                    record: nested, label: innerLabel, key: innerKey, to: &scratch,
                    childIDBase: "\(childIDBase)/\(childOffset)", childOffset: &scratchOffset,
                    dataType: dataType, systemImage: systemImage)
                // Only the group changes, so the property keeps what its English
                // label said about it.
                node.properties += scratch.properties.map { property in
                    var property = property
                    property.group = "\(label): \(property.group ?? innerLabel)"
                    return property
                }
                node.children += scratch.children
            case let records as [[String: Any]]:
                node.children += children(
                    from: records, label: "\(label): \(innerLabel)",
                    idBase: "\(childIDBase)/\(childOffset)", dataType: dataType,
                    systemImage: systemImage)
                childOffset += 1
            default:
                if let innerValue, let text = HardwareLabel.value(innerValue, key: innerKey) {
                    node.properties.append(HardwareProperty(innerLabel, text, group: label))
                }
            }
        }
    }

    /// An array of records: each with a `_name` is an item; a single-key record
    /// whose value is a record (Bluetooth's `{"MX Master 3": {...}}`) is named
    /// by that key; anything else is numbered after the array's label.
    private static func children(
        from records: [[String: Any]], label: String, idBase: String, dataType: String,
        systemImage: String
    ) -> [HardwareNode] {
        records.enumerated().map { index, record in
            let childID = "\(idBase)/\(index)"
            if record["_name"] == nil, record.count == 1, let key = record.keys.first,
                let inner = record[key] as? [String: Any]
            {
                var child = node(
                    from: inner, id: childID, dataType: dataType, systemImage: systemImage,
                    fallbackTitle: key)
                child.title = key
                if child.subtitle == nil { child.subtitle = label }
                return child
            }
            var child = node(
                from: record, id: childID, dataType: dataType, systemImage: systemImage,
                fallbackTitle: records.count == 1
                    ? label : t("%1$@ %2$@", label, "\(index + 1)"))
            if child.subtitle == nil, record["_name"] != nil { child.subtitle = label }
            return child
        }
    }

    private static func subtitle(for item: [String: Any], dataType: String) -> String? {
        if dataType == "SPNetworkDataType", item["interface"] != nil || item["hardware"] != nil {
            return isConnected(item) ? t("Connected") : t("Not connected")
        }
        // A volume's room says more about it than its format.
        if dataType == "SPStorageDataType",
            let size = (item["size_in_bytes"] as? NSNumber)?.uint64Value,
            let free = ((item[usableKey] ?? item["free_space_in_bytes"]) as? NSNumber)?.uint64Value
        {
            return t(
                "%1$@ available of %2$@", ByteFormat.string(free, fractionDigits: 1),
                ByteFormat.string(size, fractionDigits: 1))
        }
        // A file server's address carries the account name.
        if dataType == "SPStorageDataType" || dataType == "SPNetworkVolumeDataType",
            let source = item["spnetworkvolume_mntfromname"] as? String
                ?? item["spnetworkvolume_fsmtnonname"] as? String
        {
            return source.hasPrefix("//") || source.contains(":/")
                ? t("File server") : t("Mounted by macOS")
        }
        for key in subtitleKeys {
            if let raw = item[key], let text = HardwareLabel.value(raw, key: key), !text.isEmpty,
                text != (item["_name"] as? String)
            {
                return text
            }
        }
        return nil
    }

    /// Identity first (model, vendor, type, serial, version), then the rest in
    /// label order, so a node's most telling facts lead.
    static func sortedKeys(of record: [String: Any]) -> [String] {
        record.keys.sorted { lhs, rhs in
            let lp = priority(of: lhs)
            let rp = priority(of: rhs)
            if lp != rp { return lp < rp }
            return HardwareLabel.label(forKey: lhs)
                .localizedCaseInsensitiveCompare(HardwareLabel.label(forKey: rhs))
                == .orderedAscending
        }
    }

    private static func priority(of key: String) -> Int {
        let lower = key.lowercased()
        let leading = [
            "model", "chip", "product", "vendor", "manufacturer", "type", "name", "serial",
            "version", "firmware", "size", "capacity", "resolution", "speed", "state", "status",
            "health", "cycle",
        ]
        for (index, stem) in leading.enumerated() where lower.contains(stem) { return index }
        if lower.hasPrefix("_") { return 40 }
        return 50
    }
}
