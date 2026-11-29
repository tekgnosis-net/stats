//
//  reader.swift
//  Stats
//
//  Created by Serhiy Mytrovtsiy on 05/03/2026
//  Using Swift 6.0
//  Running on macOS 26.3
//
//  Copyright © 2026 Serhiy Mytrovtsiy. All rights reserved.
//  

import Cocoa
import EventKit
import Kit

internal struct CalendarEvent_t {
    let title: String
    let start: Date
    let end: Date
    let isAllDay: Bool
    let color: NSColor
}

internal struct CalendarSource_t {
    let id: String
    let title: String
    let account: String
    let color: NSColor
}

internal class CalendarEvents {
    static let shared = CalendarEvents()
    
    // posted on the main queue when the events to display may have changed
    static let changed = Notification.Name("eu.exelban.Stats.Clock.calendarEvents.changed")
    // posted on the main queue when the list of calendars or the access state may have changed
    static let sourcesChanged = Notification.Name("eu.exelban.Stats.Clock.calendarEvents.sourcesChanged")
    
    static let limits: [Int] = [3, 5, 8, 10, 15, 20]
    
    private let title: String = ModuleType.clock.stringValue
    private let queue = DispatchQueue(label: "eu.exelban.Stats.Clock.calendarEvents", qos: .utility)
    private lazy var store: EKEventStore = EKEventStore()
    private var observer: NSObjectProtocol?
    
    var enabled: Bool {
        get { Store.shared.bool(key: "\(self.title)_calendarEvents", defaultValue: false) }
        set { Store.shared.set(key: "\(self.title)_calendarEvents", value: newValue) }
    }
    var limit: Int {
        get { min(max(Store.shared.int(key: "\(self.title)_calendarEventsLimit", defaultValue: 5), 1), 20) }
        set { Store.shared.set(key: "\(self.title)_calendarEventsLimit", value: min(max(newValue, 1), 20)) }
    }
    // identifiers of the calendars that must not be displayed, so new calendars are shown by default
    var excluded: Set<String> {
        get { Set(Store.shared.array(key: "\(self.title)_calendarEventsExcluded", defaultValue: []).compactMap { $0 as? String }) }
        set { Store.shared.set(key: "\(self.title)_calendarEventsExcluded", value: Array(newValue)) }
    }
    
    var authorized: Bool {
        let status = EKEventStore.authorizationStatus(for: .event)
        if #available(macOS 14.0, *) {
            return status == .fullAccess
        }
        return status == .authorized
    }
    var canRequest: Bool {
        EKEventStore.authorizationStatus(for: .event) == .notDetermined
    }
    
    private init() {
        self.observer = NotificationCenter.default.addObserver(forName: .EKEventStoreChanged, object: nil, queue: .main) { [weak self] _ in
            self?.notify()
        }
    }
    
    deinit {
        if let observer = self.observer {
            NotificationCenter.default.removeObserver(observer)
        }
    }
    
    func notify(sources: Bool = true) {
        DispatchQueue.main.async {
            NotificationCenter.default.post(name: CalendarEvents.changed, object: nil)
            if sources {
                NotificationCenter.default.post(name: CalendarEvents.sourcesChanged, object: nil)
            }
        }
    }
    
    func requestAccess() {
        if #available(macOS 14.0, *) {
            self.store.requestFullAccessToEvents { [weak self] _, _ in
                self?.notify()
            }
        } else {
            self.store.requestAccess(to: .event) { [weak self] _, _ in
                self?.notify()
            }
        }
    }
    
    func openSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Calendars") {
            NSWorkspace.shared.open(url)
        }
    }
    
    func sources() -> [CalendarSource_t] {
        guard self.authorized else { return [] }
        return self.store.calendars(for: .event).map {
            CalendarSource_t(id: $0.calendarIdentifier, title: $0.title, account: $0.source?.title ?? "", color: $0.color ?? .systemGray)
        }.sorted {
            if $0.account != $1.account {
                return $0.account.localizedCaseInsensitiveCompare($1.account) == .orderedAscending
            }
            return $0.title.localizedCaseInsensitiveCompare($1.title) == .orderedAscending
        }
    }
    
    // fetches the events of the selected calendars in the background, the completion is called on the main queue
    func events(from start: Date, to end: Date, completion: @escaping ([CalendarEvent_t]) -> Void) {
        guard self.enabled, self.authorized else {
            completion([])
            return
        }
        let excluded = self.excluded
        let store = self.store
        self.queue.async {
            var list: [CalendarEvent_t] = []
            // an empty list of calendars means "all calendars" for the predicate, so it must be skipped
            let calendars = store.calendars(for: .event).filter { !excluded.contains($0.calendarIdentifier) }
            if !calendars.isEmpty {
                let predicate = store.predicateForEvents(withStart: start, end: end, calendars: calendars)
                list = store.events(matching: predicate).map {
                    CalendarEvent_t(
                        title: $0.title ?? "",
                        start: $0.startDate ?? start,
                        end: $0.endDate ?? $0.startDate ?? start,
                        isAllDay: $0.isAllDay,
                        color: $0.calendar?.color ?? .systemGray
                    )
                }
            }
            DispatchQueue.main.async {
                completion(list)
            }
        }
    }
}

internal class ClockReader: Reader<Date> {
    private let title: String = ModuleType.clock.stringValue
    
    private let queue = DispatchQueue(label: "eu.exelban.Stats.Clock.ntp.sync", qos: .default)
    private let requestQueue = DispatchQueue(label: "eu.exelban.Stats.Clock.ntp.request", qos: .utility)
    private var _offset: TimeInterval = 0
    private var offset: TimeInterval {
        get { self.queue.sync { self._offset } }
        set { self.queue.sync { self._offset = newValue } }
    }
    private var now: Date { Date().addingTimeInterval(self.offset) }
    
    private var ntpSync: Bool {
        get { Store.shared.bool(key: "\(self.title)_ntpSync", defaultValue: false) }
        set { Store.shared.set(key: "\(self.title)_ntpSync", value: newValue) }
    }
    
    private var ntpServer: String {
        get { Store.shared.string(key: "\(self.title)_ntpServer", defaultValue: "pool.ntp.org") }
        set { Store.shared.set(key: "\(self.title)_ntpServer", value: newValue) }
    }
    
    public override func setup() {
        self.alignToSecondBoundary = true
        self.syncWithNTP()
    }
    
    public override func read() {
        let date = self.ntpSync ? self.now : Date()
        
        self.callback(date)
        
        if Calendar.current.component(.second, from: date) == 0 {
            self.syncWithNTP()
        }
    }
    
    private func syncWithNTP() {
        guard self.ntpSync else {
            self.offset = 0
            return
        }
        
        let server = self.ntpServer
        self.requestQueue.async { [weak self] in
            guard let self else { return }
            guard let serverDate = self.requestTime(server: server) else { return }
            let newOffset = serverDate.timeIntervalSince(Date())
            self.offset = newOffset
            self.alignOffset = newOffset
        }
    }
    
    private func requestTime(server: String, timeout: TimeInterval = 2.0) -> Date? {
        let host = CFHostCreateWithName(nil, server as CFString).takeRetainedValue()
        var resolved: DarwinBoolean = false
        let started = CFHostStartInfoResolution(host, .addresses, nil)
        guard started else { return nil }
        
        guard
            let unmanaged = CFHostGetAddressing(host, &resolved),
            resolved.boolValue,
            let addresses = unmanaged.takeUnretainedValue() as? [Data],
            let first = addresses.first
        else { return nil }
        
        let socketFD = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard socketFD >= 0 else { return nil }
        defer { close(socketFD) }
        
        var tv = timeval(tv_sec: Int(timeout), tv_usec: 0)
        setsockopt(socketFD, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        
        var addrStorage = sockaddr_storage()
        first.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            memcpy(&addrStorage, base, min(raw.count, MemoryLayout<sockaddr_storage>.size))
        }
        
        guard addrStorage.ss_family == sa_family_t(AF_INET) else { return nil }
        withUnsafeMutablePointer(to: &addrStorage) {
            $0.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { p in
                p.pointee.sin_port = in_port_t(123).bigEndian
            }
        }
        
        var packet = Data(count: 48)
        packet[0] = 0x1B
        let sent = packet.withUnsafeBytes { ptr in
            withUnsafePointer(to: &addrStorage) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                    sendto(socketFD, ptr.baseAddress, ptr.count, 0, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
        }
        guard sent == 48 else { return nil }
        
        var recvBuf = Data(count: 48)
        let received = recvBuf.withUnsafeMutableBytes { ptr in
            recv(socketFD, ptr.baseAddress, ptr.count, 0)
        }
        guard received >= 48 else { return nil }
        
        let seconds1900: UInt32 = recvBuf.withUnsafeBytes { ptr in
            let b = ptr.bindMemory(to: UInt8.self)
            return (UInt32(b[40]) << 24) | (UInt32(b[41]) << 16) | (UInt32(b[42]) << 8) | UInt32(b[43])
        }
        
        return Date(timeIntervalSince1970: TimeInterval(seconds1900) - 2_208_988_800)
    }
}
