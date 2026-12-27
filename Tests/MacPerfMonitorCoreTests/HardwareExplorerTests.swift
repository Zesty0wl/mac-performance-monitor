import XCTest

@testable import MacPerfMonitorCore

final class HardwareExplorerTests: XCTestCase {
    // MARK: - Labels

    func testKnownAndUnknownKeysReadAsEnglish() {
        XCTAssertEqual(
            HardwareLabel.label(forKey: "spdisplays_mtlgpufamilysupport"), "Metal support")
        XCTAssertEqual(HardwareLabel.label(forKey: "USBDeviceKeyLinkSpeed"), "Link speed")
        XCTAssertEqual(
            HardwareLabel.label(forKey: "controller_firmwareVersion"), "Firmware version")
        XCTAssertEqual(HardwareLabel.label(forKey: "sppower_battery_cycle_count"), "Cycle count")
        XCTAssertEqual(HardwareLabel.label(forKey: "_spdisplays_pixels"), "Pixels")
        XCTAssertEqual(HardwareLabel.label(forKey: "spnvme_trim_support"), "TRIM support")
        // Never seen before: prefix stripped, words split, acronyms fixed.
        XCTAssertEqual(HardwareLabel.label(forKey: "spfoo_link_width"), "Link width")
        XCTAssertEqual(
            HardwareLabel.label(forKey: "USBDeviceKeyFirmwareRevision"), "Firmware revision")
        XCTAssertEqual(HardwareLabel.label(forKey: "some_bsd_name_thing"), "Some BSD name thing")
        XCTAssertEqual(HardwareLabel.label(forKey: "device_serial_num"), "Serial number")
        XCTAssertEqual(HardwareLabel.title(forName: "hardware_overview"), "System Information")
        XCTAssertEqual(
            HardwareLabel.title(forName: "thunderboltusb4_bus_2"), "Thunderbolt/USB4 bus 2")
        XCTAssertEqual(HardwareLabel.title(forName: "USB 3.1 Bus"), "USB 3.1 Bus")
    }

    func testValuesLoseReporterPrefixes() {
        XCTAssertEqual(HardwareLabel.value("spdisplays_yes", key: "x"), "Yes")
        XCTAssertEqual(
            HardwareLabel.value("spdisplays_built-in-liquid-retina-xdr", key: "x"),
            "Built-in Liquid Retina XDR")
        XCTAssertEqual(HardwareLabel.value("sppci_vendor_Apple", key: "x"), "Apple")
        XCTAssertEqual(HardwareLabel.value("coreaudio_device_type_hdmi", key: "x"), "HDMI")
        XCTAssertEqual(HardwareLabel.value("attrib_on", key: "x"), "On")
        XCTAssertEqual(
            HardwareLabel.value("receptacle_no_devices_connected", key: "x"), "No devices connected"
        )
        XCTAssertEqual(HardwareLabel.value("activation_lock_enabled", key: "x"), "Enabled")
        XCTAssertEqual(HardwareLabel.value("spdisplays_metal4", key: "x"), "Metal 4")
        XCTAssertEqual(HardwareLabel.value("TRUE", key: "x"), "Yes")
        XCTAssertEqual(HardwareLabel.value("no", key: "x"), "No")
        XCTAssertEqual(HardwareLabel.value("21.05\n", key: "x"), "21.05")
        XCTAssertNil(HardwareLabel.value("  ", key: "x"))
        // Prose passes through untouched.
        XCTAssertEqual(HardwareLabel.value("Apple M3 Pro", key: "x"), "Apple M3 Pro")
        XCTAssertEqual(HardwareLabel.value("Up to 40 Gb/s", key: "x"), "Up to 40 Gb/s")
        XCTAssertEqual(HardwareLabel.value("APPLE SSD AP0512Z", key: "x"), "APPLE SSD AP0512Z")
        XCTAssertEqual(HardwareLabel.value("0x1200003564fefb", key: "x"), "0x1200003564fefb")
    }

    func testNumbersFormatByKey() {
        let bytes = HardwareLabel.value(NSNumber(value: 494_384_795_648), key: "size_in_bytes")
        XCTAssertEqual(bytes, "460.43 GB (494,384,795,648 bytes)")
        XCTAssertEqual(
            HardwareLabel.value(NSNumber(value: 48000), key: "coreaudio_device_srate"), "48,000 Hz")
        XCTAssertEqual(HardwareLabel.value(NSNumber(value: 10), key: "Disk Sleep Timer"), "10 min")
        XCTAssertEqual(HardwareLabel.value(NSNumber(value: 0), key: "System Sleep Timer"), "Never")
        XCTAssertEqual(
            HardwareLabel.value(NSNumber(value: 100), key: "sppower_battery_state_of_charge"),
            "100%")
        XCTAssertEqual(HardwareLabel.value(NSNumber(value: 2), key: "coreaudio_device_output"), "2")
        XCTAssertEqual(
            HardwareLabel.value(["full-duplex", "spnetwork_yes"], key: "MediaOptions"),
            "Full Duplex, Yes")
        XCTAssertNil(HardwareLabel.value([String](), key: "MediaOptions"))
    }

    // MARK: - system_profiler parsing

    private static let fixture = """
        {
          "SPDisplaysDataType" : [
            {
              "_name" : "Apple M3 Pro",
              "spdisplays_mtlgpufamilysupport" : "spdisplays_metal4",
              "spdisplays_ndrvs" : [
                {
                  "_name" : "Color LCD",
                  "_spdisplays_pixels" : "3600 x 2250",
                  "_spdisplays_resolution" : "1800 x 1125 @ 120.00Hz",
                  "spdisplays_connection_type" : "spdisplays_internal",
                  "spdisplays_display_type" : "spdisplays_built-in-liquid-retina-xdr",
                  "spdisplays_main" : "spdisplays_yes"
                },
                {
                  "_name" : "BenQ MA320U",
                  "_spdisplays_pixels" : "7680 x 4320",
                  "_spdisplays_resolution" : "3840 x 2160 @ 60.00Hz",
                  "spdisplays_rotation" : "spdisplays_supported"
                }
              ],
              "spdisplays_vendor" : "sppci_vendor_Apple",
              "sppci_cores" : "14",
              "sppci_model" : "Apple M3 Pro"
            }
          ],
          "SPStorageDataType" : [
            {
              "_name" : "Macintosh HD - Data",
              "bsd_name" : "disk3s1",
              "file_system" : "APFS",
              "free_space_in_bytes" : 24946704384,
              "mount_point" : "/System/Volumes/Data",
              "physical_drive" : {
                "device_name" : "APPLE SSD AP0512Z",
                "is_internal_disk" : "yes",
                "medium_type" : "ssd",
                "smart_status" : "Verified"
              },
              "size_in_bytes" : 494384795648
            }
          ],
          "SPBluetoothDataType" : [
            {
              "controller_properties" : {
                "controller_address" : "80:A9:97:21:58:C1",
                "controller_chipset" : "BCM_4388",
                "controller_state" : "attrib_on"
              },
              "device_connected" : [
                { "MX Master 3" : { "device_address" : "F2:98:8E:17:38:D9", "device_minorType" : "Mouse" } }
              ],
              "device_not_connected" : [
                { "iPad" : { "device_address" : "34:31:8F:69:35:42" } }
              ]
            }
          ],
          "SPUSBHostDataType" : [
            { "_name" : "USB 3.1 Bus", "Driver" : "AppleT8122USBXHCI", "USBKeyLocationID" : "0x02000000" },
            {
              "_items" : [
                {
                  "_items" : [
                    {
                      "_name" : "USB 10/100/1000 LAN",
                      "USBDeviceKeyLinkSpeed" : "5 Gb/s",
                      "USBDeviceKeyVendorID" : "0x0bda",
                      "USBDeviceKeyVendorName" : "Realtek"
                    }
                  ],
                  "_name" : "USB3.1 Hub",
                  "USBDeviceKeyVendorID" : "0x2109",
                  "USBDeviceKeyVendorName" : "Anker"
                }
              ],
              "_name" : "USB 3.1 Bus",
              "Driver" : "AppleT8122USBXHCI"
            }
          ],
          "SPThunderboltDataType" : [
            { "_name" : "thunderboltusb4_bus_2", "receptacle_1_tag" : { "current_speed_key" : "Up to 40 Gb/s", "receptacle_status_key" : "receptacle_no_devices_connected" } },
            { "_name" : "thunderboltusb4_bus_1", "receptacle_1_tag" : { "current_speed_key" : "Up to 40 Gb/s" } }
          ]
        }
        """.data(using: .utf8)!

    private func items(_ type: String) -> [[String: Any]] {
        SystemProfilerRunner.parse(Self.fixture, dataType: type) ?? []
    }

    func testDisplaysBecomeNestedNodesWithReadableProperties() {
        let nodes = SystemProfilerNodes.nodes(
            from: items("SPDisplaysDataType"), parentID: "displays", dataType: "SPDisplaysDataType",
            systemImage: "display")
        XCTAssertEqual(nodes.count, 1)
        let gpu = nodes[0]
        XCTAssertEqual(gpu.title, "Apple M3 Pro")
        XCTAssertEqual(gpu.id, "displays/SPDisplaysDataType/0")
        XCTAssertTrue(gpu.properties.contains(HardwareProperty("Metal support", "Metal 4")))
        XCTAssertTrue(gpu.properties.contains(HardwareProperty("Vendor", "Apple")))
        XCTAssertTrue(gpu.properties.contains(HardwareProperty("Total number of cores", "14")))
        XCTAssertEqual(gpu.children.map(\.title), ["Color LCD", "BenQ MA320U"])
        let lcd = gpu.children[0]
        XCTAssertEqual(lcd.subtitle, "Built-in Liquid Retina XDR")
        XCTAssertTrue(lcd.properties.contains(HardwareProperty("Pixels", "3600 x 2250")))
        XCTAssertTrue(lcd.properties.contains(HardwareProperty("Main display", "Yes")))
        XCTAssertTrue(lcd.properties.contains(HardwareProperty("Connection type", "Internal")))
        XCTAssertTrue(
            gpu.children[1].properties.contains(HardwareProperty("Rotation", "Supported")))
        // Ids are unique across the tree.
        let ids = gpu.flattened().map(\.id)
        XCTAssertEqual(Set(ids).count, ids.count)
    }

    func testNestedRecordsBecomeGroupedProperties() {
        let nodes = SystemProfilerNodes.nodes(
            from: items("SPStorageDataType"), parentID: "storage", dataType: "SPStorageDataType",
            systemImage: "internaldrive")
        let volume = nodes[0]
        XCTAssertEqual(volume.title, "Macintosh HD - Data")
        XCTAssertEqual(volume.subtitle, "23.2 GB available of 460.4 GB")
        XCTAssertTrue(volume.children.isEmpty)
        XCTAssertEqual(volume.propertyGroups, [nil, "Physical drive"])
        let drive = volume.properties(in: "Physical drive")
        XCTAssertTrue(
            drive.contains(
                HardwareProperty("Device name", "APPLE SSD AP0512Z", group: "Physical drive")))
        XCTAssertTrue(
            drive.contains(HardwareProperty("Medium type", "SSD", group: "Physical drive")))
        XCTAssertTrue(drive.contains(HardwareProperty("Internal", "Yes", group: "Physical drive")))
        XCTAssertTrue(
            volume.properties.contains { $0.label == "Capacity" && $0.value.hasPrefix("460.43 GB") }
        )
    }

    func testSingleKeyRecordsAreNamedByTheirKey() {
        let nodes = SystemProfilerNodes.nodes(
            from: items("SPBluetoothDataType"), parentID: "bluetooth",
            dataType: "SPBluetoothDataType",
            systemImage: "b")
        let controller = nodes[0]
        XCTAssertEqual(controller.propertyGroups, ["Controller"])
        XCTAssertTrue(
            controller.properties.contains(
                HardwareProperty("Chipset", "BCM_4388", group: "Controller")))
        XCTAssertTrue(
            controller.properties.contains(HardwareProperty("State", "On", group: "Controller")))
        XCTAssertEqual(controller.children.map(\.title), ["MX Master 3", "iPad"])
        XCTAssertEqual(controller.children[0].subtitle, "Mouse")
        XCTAssertEqual(controller.children[1].subtitle, "Not connected")
        XCTAssertTrue(
            controller.children[0].properties.contains(
                HardwareProperty("Address", "F2:98:8E:17:38:D9")))
    }

    func testUSBTreeKeepsItsDepth() {
        let nodes = SystemProfilerNodes.nodes(
            from: items("SPUSBHostDataType"), parentID: "usb", dataType: "SPUSBHostDataType",
            systemImage: "u")
        XCTAssertEqual(nodes.count, 2)
        let bus = nodes[1]
        XCTAssertEqual(bus.children.count, 1)
        let hub = bus.children[0]
        XCTAssertEqual(hub.title, "USB3.1 Hub")
        XCTAssertEqual(hub.subtitle, "Anker")
        XCTAssertEqual(hub.children[0].title, "USB 10/100/1000 LAN")
        XCTAssertTrue(hub.children[0].properties.contains(HardwareProperty("Link speed", "5 Gb/s")))
        XCTAssertEqual(hub.children[0].path(to: hub.children[0].id)?.count, 1)
        XCTAssertEqual(
            bus.path(to: hub.children[0].id)?.map(\.title),
            ["USB 3.1 Bus", "USB3.1 Hub", "USB 10/100/1000 LAN"])
    }

    // MARK: - Sections, search, report

    private struct FixtureRunner: SystemProfilerRunning {
        func items(for dataType: String) -> [[String: Any]]? {
            if dataType == "SPUSBHostDataType" { return nil }
            if dataType == "SPUSBDataType" {
                return SystemProfilerRunner.parse(
                    HardwareExplorerTests.fixture, dataType: "SPUSBHostDataType")
            }
            return SystemProfilerRunner.parse(HardwareExplorerTests.fixture, dataType: dataType)
                ?? []
        }
    }

    func testSectionFallsBackWhenPrimaryTypeDoesNotReport() throws {
        let spec = try XCTUnwrap(HardwareInventory.spec(withID: "usb"))
        let section = HardwareInventory.capture(spec, runner: FixtureRunner())
        XCTAssertEqual(section.root.children.count, 2)
        XCTAssertEqual(section.note, "SPUSBHostDataType did not report")
        XCTAssertEqual(section.facts.usbDeviceCount, 2)
        XCTAssertEqual(section.root.children[1].id, "usb/SPUSBDataType/1")
    }

    func testSearchRanksTitlesAboveProperties() throws {
        let usb = HardwareInventory.capture(
            try XCTUnwrap(HardwareInventory.spec(withID: "usb")), runner: FixtureRunner())
        let displays = HardwareInventory.capture(
            try XCTUnwrap(HardwareInventory.spec(withID: "displays")), runner: FixtureRunner())
        let hits = HardwareSearch.results(in: [usb, displays], query: "realtek")
        XCTAssertEqual(hits.first?.node.title, "USB 10/100/1000 LAN")
        XCTAssertEqual(hits.first?.path, ["USB", "USB 3.1 Bus", "USB3.1 Hub"])
        XCTAssertTrue(hits.first?.matchedProperties.contains { $0.label == "Vendor" } ?? false)
        let byTitle = HardwareSearch.results(in: [usb, displays], query: "usb")
        XCTAssertEqual(byTitle.first?.node.id, "usb")
        XCTAssertTrue(byTitle.contains { $0.node.title == "USB3.1 Hub" })
        XCTAssertTrue(HardwareSearch.results(in: [usb, displays], query: "   ").isEmpty)
        let lcd = HardwareSearch.results(in: [usb, displays], query: "retina")
        XCTAssertEqual(lcd.first?.node.title, "Color LCD")
    }

    // MARK: - Attention

    private func volume(
        _ name: String, _ mount: String, free: UInt64, image: Bool = false, writable: Bool = true,
        usable: UInt64? = nil, backup: Bool = false, container: String? = nil
    ) -> HardwareFacts.Volume {
        HardwareFacts.Volume(
            name: name, mountPoint: mount, capacityBytes: 1000 << 30, freeBytes: free << 30,
            isInternal: true, usableBytes: usable.map { $0 << 30 }, isDiskImage: image,
            isWritable: writable, isBackup: backup, container: container)
    }

    func testAttentionJudgesOnlyVolumesThatCanRunShort() {
        var facts = HardwareFacts()
        facts.volumes = [
            // Little is free, but macOS can clear plenty.
            volume("Startup", "/", free: 20, writable: false, usable: 300),
            volume("Low", "/Volumes/Low", free: 80),
            volume("Full", "/Volumes/Full", free: 30),
            volume("Installer", "/Volumes/Installer", free: 0, image: true),
            volume("Disc", "/Volumes/Disc", free: 1, writable: false),
            volume("Time Machine", "/Volumes/TM", free: 5, backup: true),
            volume("Simulator", "/private/var/run/x", free: 0),
        ]
        let items = HardwareAttention.items(for: facts, lowDiskPercent: 10)
        XCTAssertEqual(items.map(\.isCritical), [false, true])
        XCTAssertTrue(items[0].title.contains("Low"))
        XCTAssertTrue(items[1].title.contains("Full"))
        facts.volumes = [volume("Startup", "/", free: 20, writable: false, usable: 60)]
        XCTAssertEqual(HardwareAttention.items(for: facts, lowDiskPercent: 10).count, 1)
    }

    func testAttentionListsBatteryAndPortWarningsButNotNotices() {
        var facts = HardwareFacts()
        facts.battery = HardwareFacts.Battery(
            cycleCount: 1000, healthPercent: 74, designCapacitymAh: nil, maxCapacitymAh: nil,
            condition: "x", chargePercent: 50, isHealthy: false)
        facts.ports = [
            HardwareFacts.PortSummary(
                nodeID: "ports/1", title: "USB-C 1", systemImage: "bolt", isConnected: true,
                headline: "Drive", lines: [],
                findings: [
                    PortFinding(id: "a", severity: .notice, title: "Slow cable", detail: ""),
                    PortFinding(id: "b", severity: .warning, title: "Blocked", detail: "d"),
                ], isCharging: false)
        ]
        let items = HardwareAttention.items(for: facts, lowDiskPercent: 10)
        XCTAssertEqual(items.map(\.nodeID), ["power", "ports/1"])
        XCTAssertEqual(items.last?.title, "USB-C 1: Blocked")
        facts.battery?.isHealthy = true
        facts.ports = nil
        XCTAssertTrue(HardwareAttention.items(for: facts, lowDiskPercent: 10).isEmpty)
    }

    // MARK: - This Mac

    func testResolutionReadsPlainly() {
        func short(_ text: String) -> String? {
            HardwareFacts.Display(
                name: "", pixelWidth: 0, pixelHeight: 0, resolution: text, isMain: true,
                isBuiltIn: false
            ).shortResolution
        }
        XCTAssertEqual(short("3008 x 1692 @ 60.00Hz"), "3008 x 1692 at 60 Hz")
        XCTAssertEqual(short("1920 x 1080 @ 59.94Hz"), "1920 x 1080 at 59.94 Hz")
        XCTAssertEqual(short("1512 x 982"), "1512 x 982")
    }

    func testSymbolMatchesTheMac() {
        XCTAssertEqual(HardwareInventory.symbol(forProduct: "MacBook Pro (14-inch)"), "macbook")
        XCTAssertEqual(HardwareInventory.symbol(forProduct: "Mac Studio"), "macstudio")
        XCTAssertEqual(HardwareInventory.symbol(forProduct: "Mac mini (2024)"), "macmini")
        XCTAssertEqual(HardwareInventory.symbol(forProduct: "iMac"), "desktopcomputer")
    }

    func testDesktopSensorsAreNotCalledBattery() {
        let sensors = [
            SMCReader.SensorReading(key: "TB0T", celsius: 30, group: SMCReader.groupBattery),
            SMCReader.SensorReading(key: "Tp01", celsius: 40, group: SMCReader.groupCPUPCores),
        ]
        let desktop = SensorInventoryReader.relabelled((sensors, []), hasBattery: false).sensors
        XCTAssertEqual(desktop.map(\.group), [SMCReader.groupOther, SMCReader.groupCPUPCores])
        XCTAssertEqual(desktop.map(\.key), ["TB0T", "Tp01"])
        let laptop = SensorInventoryReader.relabelled((sensors, []), hasBattery: true).sensors
        XCTAssertEqual(laptop, sensors)
    }

    func testRawNamesReadAsWords() {
        XCTAssertEqual(HardwareLabel.title(forName: "Wi-Fi"), "Wi-Fi")
        XCTAssertEqual(HardwareLabel.label(forKey: "IPv4"), "IPv4")
        XCTAssertEqual(HardwareLabel.label(forKey: "AC Power"), "AC power")
        XCTAssertEqual(HardwareLabel.title(forName: "spcardreader"), "SD card reader")
        let memory = SystemProfilerNodes.nodes(
            from: [["dimm_type": "LPDDR5"]], parentID: "memory", dataType: "SPMemoryDataType",
            systemImage: "memorychip")
        XCTAssertEqual(memory.first?.title, "Memory chips")
        // Several are still told apart by number.
        let modules = SystemProfilerNodes.nodes(
            from: [["dimm_type": "a"], ["dimm_type": "b"]], parentID: "memory",
            dataType: "SPMemoryDataType", systemImage: "memorychip")
        XCTAssertEqual(modules.map(\.title), ["Item 1", "Item 2"])
    }

    func testConnectedNetworksAndUserVolumesComeFirst() {
        let networks: [[String: Any]] = [
            ["_name": "A", "interface": "en8"],
            ["_name": "B", "interface": "en0", "IPv4": ["Addresses": ["10.0.0.2"]]],
        ]
        let nodes = SystemProfilerNodes.nodes(
            from: SystemProfilerNodes.ordered(networks, dataType: "SPNetworkDataType"),
            parentID: "network", dataType: "SPNetworkDataType", systemImage: "network")
        XCTAssertEqual(nodes.map(\.title), ["B", "A"])
        XCTAssertEqual(nodes.map(\.subtitle), ["Connected", "Not connected"])
        let volumes: [[String: Any]] = [
            ["_name": "Sim", "mount_point": "/private/x"],
            ["_name": "Ext", "mount_point": "/Volumes/E"],
            ["_name": "HD", "mount_point": "/"],
        ]
        XCTAssertEqual(
            SystemProfilerNodes.ordered(volumes, dataType: "SPStorageDataType")
                .compactMap { $0["_name"] as? String }, ["HD", "Ext", "Sim"])
    }

    // MARK: - Search and identifiers

    func testSearchIgnoresHyphensAndTakesWordsInAnyOrder() {
        let card = HardwareNode(
            id: "wifi/0", title: "Wi-Fi (en1)", systemImage: "wifi",
            properties: [HardwareProperty("Channel", "40"), HardwareProperty("Noise", "-86 dBm")])
        let section = HardwareSection(
            id: "wifi", title: "Wi-Fi", systemImage: "wifi",
            root: HardwareNode(id: "wifi", title: "Wi-Fi", systemImage: "wifi", children: [card]))
        XCTAssertEqual(HardwareSearch.results(in: [section], query: "wifi").first?.node.id, "wifi")
        for query in ["wifi channel", "channel wi-fi"] {
            let hits = HardwareSearch.results(in: [section], query: query)
            XCTAssertEqual(hits.map(\.node.id), ["wifi/0"], query)
            XCTAssertEqual(hits.first?.matchedProperties.map(\.label), ["Channel"], query)
        }
        XCTAssertTrue(HardwareSearch.results(in: [section], query: "wifi battery").isEmpty)
    }

    func testSearchPutsThePageBeforeTheThings() {
        func section(_ id: String, _ title: String, child: String) -> HardwareSection {
            HardwareSection(
                id: id, title: title, systemImage: "x",
                root: HardwareNode(
                    id: id, title: title, systemImage: "x",
                    children: [HardwareNode(id: "\(id)/0", title: child, systemImage: "x")]))
        }
        let sections = [
            section("processor", "Processor", child: "Apple M1 Ultra"),
            section("graphics", "Graphics", child: "Apple M1 Ultra"),
            section("storage", "Storage", child: "APPLE SSD"),
            section("sensors", "Sensors", child: "CPU die (P cores)"),
            section("sensors2", "Sensors", child: "SSD"),
            section("network", "Network", child: "Wi-Fi"),
            section("wifi", "Wi-Fi", child: "Wi-Fi (en1)"),
        ]
        for (query, first) in [
            ("wifi", "wifi"), ("cpu", "processor"), ("GPU", "graphics"), ("ssd", "storage"),
        ] {
            XCTAssertEqual(
                HardwareSearch.results(in: sections, query: query).first?.node.id, first, query)
        }
        XCTAssertTrue(HardwareSearch.highlights("Channel 40", query: "wifi channel"))
        XCTAssertFalse(HardwareSearch.highlights("Noise", query: "wifi channel"))
        XCTAssertFalse(HardwareSearch.highlights("System macOS", query: "mac address"))
    }

    // MARK: - Leaving identifiers out

    /// A Mac nobody renamed, on a network with every kind of address.
    private func identifyingSnapshot() -> HardwareSnapshot {
        let node = HardwareNode(
            id: "x/EXAMPLE12345", title: "Mac Studio", subtitle: "//sam@nas.example/Films",
            systemImage: "printer",
            properties: [
                HardwareProperty("Serial number", "EXAMPLE12345"),
                HardwareProperty("Cable serial number", "CBL00112233"),
                HardwareProperty("Computer name", "Mac Studio"),
                HardwareProperty("Model", "Mac Studio, Mac13,2"),
                HardwareProperty("Firmware version", "24.2.643.5970"),
                HardwareProperty("Driver version", "10.15.7"),
                HardwareProperty("Other version", "5.10.1.2"),
                HardwareProperty("Built", "Oct 13 20:54:01"),
                HardwareProperty("Network", "SamsHouse"),
                HardwareProperty("DNS servers", "81.2.69.160"),
                HardwareProperty("Domain", "home.example"),
                HardwareProperty("Queue", "ipp://printer.example/EXAMPLE12345"),
                HardwareProperty("Seen", "02:00:5e:10:00:01 at 192.168.1.1, 10.0.0.7, 2001:db8::7"),
                HardwareProperty("Printer", "HP02005E1000AB"),
                HardwareProperty("Mounted from", "films.example:/export/films"),
                HardwareProperty("Proxy server (HTTP)", "proxy.example"),
                HardwareProperty("HTTP proxy", "Enabled"),
                HardwareProperty("Print address", "socket://spool.example:9100"),
                HardwareProperty("Website", "https://www.apple.com/mac"),
                HardwareProperty("Volume UUID", "00000000-1111-4222-8333-444444444444"),
                HardwareProperty("Path", "/Users/sam/Library"),
            ])
        var facts = HardwareFacts()
        facts.productName = "Mac Studio"
        facts.serialNumber = "EXAMPLE12345"
        facts.bootTime = Date(timeIntervalSince1970: 1_000)
        facts.volumes = [volume("Films", "/Volumes/EXAMPLE12345", free: 5)]
        facts.ports = [
            HardwareFacts.PortSummary(
                nodeID: "x/EXAMPLE12345", title: "USB-C 1", systemImage: "x", isConnected: true,
                headline: "Drive CBL00112233", lines: [], findings: [], isCharging: false)
        ]
        return HardwareSnapshot(
            sections: [
                HardwareSection(id: "x", title: "X", systemImage: "x", root: node, facts: facts)
            ], capturedAt: Date(timeIntervalSince1970: 0))
    }

    func testRedactionRemovesIdentifiersAndKeepsTheRest() throws {
        let snapshot = identifyingSnapshot()
        let redacted = HardwarePrivacy.redacted(snapshot)
        let report = HardwareReport.text(for: redacted)
        let json = String(decoding: try HardwareReport.json(for: redacted), as: UTF8.self)
        for text in [report, json] {
            for secret in [
                "EXAMPLE12345", "CBL00112233", "sam@", "/sam", "nas.example", "192.168",
                "10.0.0.7",
                "02:00", "4222-8333", "02005E1000AB", "2001:db8", "SamsHouse", "81.2.69.160",
                "home.example",
                "printer.example", "films.example", "proxy.example", "spool.example",
            ] {
                XCTAssertFalse(text.contains(secret), secret)
            }
        }
        for kept in [
            "Mac Studio, Mac13,2", "24.2.643.5970", "10.15.7", "5.10.1.2", "20:54:01",
            "HTTP proxy: Enabled", "Library", "https://www.apple.com/mac",
        ] {
            XCTAssertTrue(report.contains(kept), kept)
        }
        XCTAssertTrue(redacted.sections[0].root.subtitle?.hasSuffix("/Films") == true)
        let facts = redacted.sections[0].facts
        XCTAssertEqual(facts.productName, "Mac Studio")
        XCTAssertEqual(facts.bootTime, snapshot.sections[0].facts.bootTime)
        // Links between the facts and the pages still match.
        XCTAssertEqual(facts.ports?.first?.nodeID, redacted.sections[0].root.id)
        // The full report is unchanged.
        XCTAssertTrue(HardwareReport.text(for: snapshot).contains("EXAMPLE12345"))
    }

    func testAnItemCopiedAloneLosesWhatTheInventoryKnows() {
        let snapshot = identifyingSnapshot()
        let item = HardwareNode(id: "y", title: "Drive CBL00112233", systemImage: "x")
        XCTAssertFalse(
            HardwarePrivacy.redacted(item, in: snapshot.sections).title.contains("CBL"))
    }

    // MARK: - Facts behind the warnings

    func testBatteryVerdictComesFromMacOS() {
        func verdict(_ health: String?) -> Bool? {
            HardwareInventory.powerFacts([
                "SPPowerDataType": [
                    ["sppower_battery_health_info": ["sppower_battery_health": health as Any]]
                ]
            ]).batteryNeedsService
        }
        XCTAssertEqual(verdict("Good"), false)
        XCTAssertEqual(verdict("Service Recommended"), true)
        XCTAssertNil(verdict("Something new"))
        var facts = HardwareFacts()
        facts.battery = HardwareFacts.Battery(
            cycleCount: nil, healthPercent: 74, designCapacitymAh: nil, maxCapacitymAh: nil,
            condition: nil, chargePercent: nil, isHealthy: true)
        facts.batteryNeedsService = true
        XCTAssertEqual(HardwareAttention.items(for: facts, lowDiskPercent: 10).count, 1)
    }

    func testVolumesInOneContainerShowOnceAndTwinDisksTwice() {
        var facts = HardwareFacts()
        facts.volumes = [
            volume("HD", "/", free: 300, container: "disk3"),
            volume("Data", "/System/Volumes/Data", free: 300, container: "disk3"),
            volume("A", "/Volumes/A", free: 0, container: "disk5"),
            volume("B", "/Volumes/B", free: 0, container: "disk6"),
        ]
        XCTAssertEqual(facts.overviewVolumes.map(\.name), ["HD", "A", "B"])
        // A backup beside another volume does not hide that it is full.
        facts.volumes = [
            volume("TM", "/Volumes/TM", free: 1, backup: true, container: "disk5"),
            volume("Films", "/Volumes/Films", free: 1, container: "disk5"),
        ]
        XCTAssertEqual(HardwareAttention.items(for: facts, lowDiskPercent: 10).count, 1)
        // More disks than the overview lists are still judged.
        facts.volumes = (0..<9).map { volume("V\($0)", "/Volumes/\($0)", free: 1) }
        XCTAssertEqual(facts.overviewVolumes.count, 6)
        XCTAssertEqual(HardwareAttention.items(for: facts, lowDiskPercent: 10).count, 9)
    }

    func testAVolumeKeepsItsPageWhenAnotherMounts() {
        func ids(_ items: [[String: Any]]) -> [String: String] {
            let nodes = SystemProfilerNodes.nodes(
                from: SystemProfilerNodes.ordered(items, dataType: "SPStorageDataType"),
                parentID: "storage", dataType: "SPStorageDataType", systemImage: "x")
            return Dictionary(uniqueKeysWithValues: nodes.map { ($0.title, $0.id) })
        }
        let data: [String: Any] = [
            "_name": "Data", "bsd_name": "disk3s5", "mount_point": "/System/Volumes/Data",
        ]
        let new: [String: Any] = [
            "_name": "New", "bsd_name": "disk7s1", "mount_point": "/Volumes/New",
        ]
        XCTAssertEqual(ids([data])["Data"], ids([data, new])["Data"])
    }

    func testANestedSerialNumberIsStillAnIdentifier() {
        let node = SystemProfilerNodes.nodes(
            from: [["outer": ["inner": ["device_serial": "ABC"], "x": "y"]]], parentID: "p",
            dataType: "SPUSBHostDataType", systemImage: "x")[0]
        XCTAssertEqual(node.properties.first { $0.value == "ABC" }?.isCovered, true)
        XCTAssertEqual(node.properties.first { $0.value == "y" }?.isIdentifier, false)
    }

    func testConnectedNeedsAnAddressTheNetworkGave() {
        func first(_ item: [String: Any]) -> String? {
            SystemProfilerNodes.nodes(
                from: [item.merging(["interface": "en0"]) { $1 }], parentID: "n",
                dataType: "SPNetworkDataType", systemImage: "x"
            ).first?.subtitle
        }
        XCTAssertEqual(first(["IPv6": ["Addresses": ["2001:db8::1"]]]), "Connected")
        XCTAssertEqual(first(["IPv6": ["Addresses": ["fe80::1"]]]), "Not connected")
        XCTAssertEqual(first(["IPv4": ["Addresses": ["169.254.3.4"]]]), "Not connected")
    }

    func testReportTextListsGroupsAndChildren() throws {
        let storage = HardwareInventory.capture(
            try XCTUnwrap(HardwareInventory.spec(withID: "storage")), runner: FixtureRunner())
        let snapshot = HardwareSnapshot(
            sections: [storage], capturedAt: Date(timeIntervalSince1970: 0))
        let text = HardwareReport.text(for: snapshot)
        XCTAssertTrue(text.contains("== Storage =="))
        XCTAssertTrue(text.contains("Macintosh HD - Data ("))
        XCTAssertTrue(text.contains("[Physical drive]"))
        XCTAssertTrue(text.contains("Device name: APPLE SSD AP0512Z"))
        let json = try HardwareReport.json(for: snapshot)
        let decoded = try JSONDecoder.hardware.decode(HardwareSnapshot.self, from: json)
        XCTAssertEqual(decoded, snapshot)
    }

    func testFactsFromProfilerItems() {
        let displays = HardwareInventory.displayFacts([
            "SPDisplaysDataType": items("SPDisplaysDataType")
        ])
        XCTAssertEqual(displays.gpuCores, 14)
        XCTAssertEqual(displays.metalSupport, "Metal 4")
        XCTAssertEqual(displays.displays?.count, 2)
        XCTAssertEqual(displays.displays?[0].pixelWidth, 3600)
        XCTAssertEqual(displays.displays?[0].isMain, true)
        XCTAssertEqual(displays.displays?[0].isBuiltIn, true)
        XCTAssertEqual(displays.displays?[1].isMain, false)
        let storage = HardwareInventory.storageFacts([
            "SPStorageDataType": items("SPStorageDataType")
        ])
        XCTAssertEqual(storage.volumes?.first?.capacityBytes, 494_384_795_648)
        XCTAssertEqual(storage.volumes?.first?.isInternal, true)
        let usb = HardwareInventory.usbFacts(["SPUSBHostDataType": items("SPUSBHostDataType")])
        XCTAssertEqual(usb.usbDeviceCount, 2)
        let tb = HardwareInventory.thunderboltFacts([
            "SPThunderboltDataType": items("SPThunderboltDataType")
        ])
        XCTAssertEqual(tb.thunderboltPortCount, 2)
        XCTAssertNil(HardwareInventory.parseDimensions("wide"))
        var merged = HardwareFacts()
        merged.merge(displays)
        merged.merge(storage)
        XCTAssertEqual(merged.gpuCores, 14)
        XCTAssertEqual(merged.volumes?.count, 1)
    }

    // MARK: - Native helpers

    func testUptimeAndByteHelpers() {
        let boot = Date(timeIntervalSince1970: 1_000_000)
        XCTAssertEqual(
            HardwareNativeReaders.uptime(since: boot, now: boot.addingTimeInterval(90_061)),
            "1 day, 1 hour, 1 minute")
        XCTAssertEqual(
            HardwareNativeReaders.uptime(since: boot, now: boot.addingTimeInterval(120)),
            "2 minutes")
        XCTAssertEqual(HardwareNativeReaders.bytes(131_072), "128 KB")
        XCTAssertEqual(HardwareNativeReaders.bytes(16_777_216), "16 MB")
        XCTAssertEqual(HardwareNativeReaders.bytes(19_327_352_832), "18 GB")
    }

    /// The real inventory, end to end, when asked for (`MPM_LIVE_HARDWARE=1`):
    /// spawns system_profiler per data type, so it is not part of the quick run.
    func testLiveInventoryCapturesEverySection() throws {
        try XCTSkipUnless(
            ProcessInfo.processInfo.environment["MPM_LIVE_HARDWARE"] == "1",
            "set MPM_LIVE_HARDWARE=1 to run the live capture")
        let start = Date()
        let snapshot = HardwareInventory.capture()
        let seconds = Date().timeIntervalSince(start)
        XCTAssertEqual(snapshot.sections.map(\.id), HardwareInventory.specs.map(\.id))
        for section in snapshot.sections {
            let count = section.root.descendantCount
            print(
                String(
                    format: "  %-14@ %4d nodes %5.2f s  %@", section.id, count,
                    section.captureSeconds, section.note ?? ""))
        }
        print(String(format: "  total %.2f s", seconds))
        let facts = snapshot.facts
        XCTAssertNotNil(facts.chipName)
        XCTAssertNotNil(facts.memoryBytes)
        XCTAssertNotNil(facts.performanceCores)
        XCTAssertNotNil(facts.gpuCores)
        XCTAssertNotNil(facts.osVersion)
        XCTAssertFalse(snapshot.sections.first { $0.id == "processor" }?.isEmpty ?? true)
        XCTAssertFalse(snapshot.sections.first { $0.id == "storage" }?.isEmpty ?? true)
        let ids = snapshot.sections.flatMap { $0.root.flattened().map(\.id) }
        XCTAssertEqual(Set(ids).count, ids.count, "node ids must be unique")
        // A value that slipped through un-humanised shows up as a reporter prefix.
        let leaked = snapshot.sections.flatMap { $0.root.flattened() }
            .flatMap(\.properties)
            .filter {
                $0.value.hasPrefix("sp") && $0.value.contains("_")
                    && $0.value == $0.value.lowercased()
            }
        XCTAssertTrue(leaked.isEmpty, "\(leaked.prefix(8))")
    }

    func testSysctlWalkFindsTheOptionalFeatures() {
        #if arch(arm64)
        let names = HardwareNativeReaders.sysctlNames(under: "hw.optional")
        XCTAssertTrue(names.contains("hw.optional.arm64"), "\(names.prefix(5))")
        XCTAssertTrue(names.allSatisfy { $0.hasPrefix("hw.optional.") })
        let features = HardwareNativeReaders.isaFeatures()
        XCTAssertTrue(features.contains { $0.name == "FEAT_LSE" && $0.supported })
        XCTAssertEqual(features.first?.name.hasPrefix("FEAT_"), true)
        #endif
    }
}

extension JSONDecoder {
    fileprivate static var hardware: JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }
}
