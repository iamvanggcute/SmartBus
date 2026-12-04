//
//  RealtimeClient.swift
//  SmartBus
//
//  Kết nối Socket.IO với backend (04 §14). Handshake `auth: { token }`.
//  Phụ xe: gửi `gps:update`, nhận `manifest:updated`, `trip:stop_arrived`, `session:revoked`.
//
//  Cần package SocketIO: https://github.com/socketio/socket.io-client-swift (16.x).
//

import Foundation
import SocketIO

extension Notification.Name {
    /// object: `ManifestRemoteChange`
    static let manifestDidChangeRemotely = Notification.Name("SmartBus.manifestDidChangeRemotely")
    static let realtimeStatusDidChange = Notification.Name("SmartBus.realtimeStatusDidChange")
    /// object: `TripLocationUpdate` (`trip:location_updated`)
    static let tripLocationDidUpdate = Notification.Name("SmartBus.tripLocationDidUpdate")
    /// userInfo["trip_id"], ["status"] (`trip:status_changed`)
    static let tripStatusDidChange = Notification.Name("SmartBus.tripStatusDidChange")
    /// userInfo["trip_id"] (`trip:stop_arrived`)
    static let tripStopDidArrive = Notification.Name("SmartBus.tripStopDidArrive")
    /// object: `AppNotification` (`notification:new`, room user:<id>)
    static let appNotificationReceived = Notification.Name("SmartBus.appNotificationReceived")
}

/// `trip:location_updated` { trip_id, vehicle_id, latitude, longitude, speed_kmh, heading, recorded_at_ms, received_at_ms }
struct TripLocationUpdate {
    let tripId: String
    let latitude: Double
    let longitude: Double
    let speedKmh: Double?
    let heading: Double?
    let recordedAtMs: Int64
}

/// `manifest:updated` { trip_id, reason, student_ids, summary_counts }
struct ManifestRemoteChange {
    let tripId: String
    let reason: String
    let studentIds: [String]

    /// Câu hiển thị cho phụ xe; `nil` khi không cần báo (ví dụ chính máy này vừa điểm danh).
    var message: String? {
        switch reason {
        case "absence_created": return "Phụ huynh vừa báo nghỉ cho \(studentIds.count) em. Danh sách đã cập nhật."
        case "absence_cancelled": return "Phụ huynh đã hủy đơn nghỉ của \(studentIds.count) em. Em sẽ đi xe như bình thường."
        case "absence_rejected": return "Đơn nghỉ của \(studentIds.count) em bị từ chối. Em sẽ đi xe như bình thường."
        case "assignment_changed": return "Giám sát viên vừa đổi danh sách học sinh của chuyến."
        case "trip_reassigned": return "Chuyến vừa được giao lại."
        default: return nil
        }
    }
}

@MainActor
final class RealtimeClient {
    static let shared = RealtimeClient()

    private var manager: SocketManager?
    private var socket: SocketIOClient?
    private var subscribedTripIds = Set<String>()
    /// Đang đổi mật khẩu trên chính máy này: server sẽ gửi `session:revoked { password_changed }`
    /// và ngắt socket TRƯỚC khi trả token mới — không được coi là bị đăng xuất.
    private var isChangingPasswordHere = false
    private var lastGpsSentAt = Date.distantPast
    /// App chuẩn gửi 5–10 giây/lần (05 §8.1).
    private let gpsInterval: TimeInterval = 5

    var isConnected: Bool { socket?.status == .connected }

    /// `http://host:port` lấy từ `APIConfig.baseURL` (bỏ `/api/v1`).
    private var serverURL: URL? {
        guard var components = URLComponents(url: APIConfig.baseURL, resolvingAgainstBaseURL: false) else { return nil }
        components.path = ""
        return components.url
    }

    func connect() {
        guard socket == nil, let token = SessionManager.shared.accessToken, let url = serverURL else { return }
        let manager = SocketManager(socketURL: url, config: [
            .log(false),
            .path("/socket.io/"),
            .compress,
            .reconnects(true),
            .reconnectWait(2),
            .reconnectWaitMax(30),
            .forceWebsockets(true)
        ])
        let socket = manager.defaultSocket
        self.manager = manager
        self.socket = socket
        registerHandlers(socket)
        socket.connect(withPayload: ["token": token])
    }

    func disconnect() {
        socket?.removeAllHandlers()
        socket?.disconnect()
        manager?.disconnect()
        socket = nil
        manager = nil
        subscribedTripIds.removeAll()
        NotificationCenter.default.post(name: .realtimeStatusDidChange, object: self)
    }

    /// Gọi ngay trước PATCH /auth/password.
    func beginPasswordChange() {
        isChangingPasswordHere = true
    }

    /// Gọi sau khi PATCH /auth/password xong. Thành công: kết nối lại bằng token mới và vào lại các room chuyến.
    func endPasswordChange(succeeded: Bool) {
        defer { isChangingPasswordHere = false }
        guard succeeded else { return }
        let trips = subscribedTripIds
        disconnect()
        subscribedTripIds = trips
        connect()
    }

    /// Vào room trip:<id>. Server chỉ tự cho vào room các chuyến đang chạy lúc kết nối,
    /// nên chuyến vừa bắt đầu phải gọi `trip:subscribe`.
    func subscribe(tripId: String) {
        subscribedTripIds.insert(tripId)
        guard isConnected else { return }
        socket?.emitWithAck("trip:subscribe", ["trip_id": tripId]).timingOut(after: 10) { _ in }
    }

    func unsubscribe(tripId: String) {
        subscribedTripIds.remove(tripId)
        guard isConnected else { return }
        socket?.emit("trip:unsubscribe", ["trip_id": tripId])
    }

    /// Gửi vị trí; mất kết nối thì bỏ qua (GPS không xếp hàng, server chỉ giữ điểm mới nhất).
    func sendGPS(tripId: String, latitude: Double, longitude: Double, speedKmh: Double?, heading: Double?, recordedAtMs: Int64) {
        guard isConnected, Date().timeIntervalSince(lastGpsSentAt) >= gpsInterval else { return }
        lastGpsSentAt = Date()
        var payload: [String: Any] = [
            "trip_id": tripId,
            "latitude": latitude,
            "longitude": longitude,
            "recorded_at_ms": recordedAtMs
        ]
        if let speedKmh { payload["speed_kmh"] = min(max(speedKmh, 0), 400) }
        if let heading { payload["heading"] = min(max(heading, 0), 360) }
        socket?.emitWithAck("gps:update", payload).timingOut(after: 10) { data in
            guard let ack = data.first as? [String: Any], ack["ok"] as? Bool == false else { return }
            let code = ack["code"] as? String
            #if DEBUG
            print("gps:update bị từ chối:", code ?? "")
            #endif
            // Chuyến vừa hoàn tất / bị hủy / giao người khác: tải lại chuyến, hết "đang chạy" thì DriverTracking tắt GPS.
            guard code == "INVALID_TRIP_STATUS" || code == "FORBIDDEN_RESOURCE" else { return }
            MainActor.assumeIsolated {
                TripSessionManager.shared.handleStatusChanged(tripId: tripId)
            }
        }
    }

    /// Server có thể tự ngắt socket khi thu hồi quyền xem một chuyến (04 §14.1, S1) mà không gửi `session:revoked`.
    /// Khi đó thư viện không chắc tự nối lại, nên sau 3 giây nếu vẫn mất kết nối thì nối lại bằng token hiện tại;
    /// sự kiện `.connect` sẽ gửi lại `trip:subscribe` cho các chuyến còn theo dõi.
    /// `disconnect()` của app gỡ handler trước nên không đi vào đây.
    private func reconnectIfDropped() {
        guard let dropped = socket else { return }
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(3))
            guard let self, self.socket === dropped, dropped.status == .disconnected,
                  let token = SessionManager.shared.accessToken else { return }
            dropped.connect(withPayload: ["token": token])
        }
    }

    /// Số trong payload Socket.IO có thể là Int, Double hoặc NSNumber.
    nonisolated private static func number(_ value: Any?) -> Double? {
        switch value {
        case let number as NSNumber: return number.doubleValue
        case let double as Double: return double
        case let int as Int: return Double(int)
        default: return nil
        }
    }

    // MARK: - Handlers

    private func registerHandlers(_ socket: SocketIOClient) {
        socket.on(clientEvent: .connect) { [weak self] _, _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                for tripId in self.subscribedTripIds { self.subscribe(tripId: tripId) }
                NotificationCenter.default.post(name: .realtimeStatusDidChange, object: self)
            }
        }
        socket.on(clientEvent: .disconnect) { [weak self] _, _ in
            MainActor.assumeIsolated {
                NotificationCenter.default.post(name: .realtimeStatusDidChange, object: self)
                self?.reconnectIfDropped()
            }
        }
        // connect_error: message là mã lỗi (UNAUTHORIZED, TOKEN_EXPIRED, TOKEN_REVOKED, ACCOUNT_SUSPENDED, ACCOUNT_INACTIVE).
        socket.on(clientEvent: .error) { [weak self] data, _ in
            let text = data.compactMap { "\($0)" }.joined(separator: " ")
            MainActor.assumeIsolated {
                let authCodes = ["TOKEN_EXPIRED", "TOKEN_REVOKED", "ACCOUNT_SUSPENDED", "ACCOUNT_INACTIVE", "UNAUTHORIZED"]
                guard let code = authCodes.first(where: { text.contains($0) }) else { return }
                // Socket cũ thử nối lại bằng token vừa bị thu hồi trong lúc máy này đổi mật khẩu.
                if self?.isChangingPasswordHere == true { return }
                self?.disconnect()
                let message = code == "TOKEN_EXPIRED" ? "Phiên đăng nhập đã hết hạn" : "Phiên đăng nhập không còn hiệu lực"
                NotificationCenter.default.post(name: .sessionDidExpire,
                                                object: ServerError(status: 401, code: code, message: message, details: [], retryAfterSeconds: nil))
            }
        }

        socket.on("manifest:updated") { data, _ in
            guard let body = data.first as? [String: Any], let tripId = body["trip_id"] as? String else { return }
            let change = ManifestRemoteChange(tripId: tripId,
                                              reason: body["reason"] as? String ?? "",
                                              studentIds: body["student_ids"] as? [String] ?? [])
            MainActor.assumeIsolated {
                TripSessionManager.shared.handleRemoteChange(change)
            }
        }

        socket.on("trip:stop_arrived") { data, _ in
            guard let body = data.first as? [String: Any], let tripId = body["trip_id"] as? String else { return }
            MainActor.assumeIsolated {
                TripSessionManager.shared.handleStopArrived(tripId: tripId)
                NotificationCenter.default.post(name: .tripStopDidArrive, object: nil, userInfo: ["trip_id": tripId])
            }
        }

        socket.on("trip:location_updated") { data, _ in
            guard let body = data.first as? [String: Any],
                  let tripId = body["trip_id"] as? String,
                  let latitude = Self.number(body["latitude"]),
                  let longitude = Self.number(body["longitude"]) else { return }
            let update = TripLocationUpdate(
                tripId: tripId, latitude: latitude, longitude: longitude,
                speedKmh: Self.number(body["speed_kmh"]), heading: Self.number(body["heading"]),
                recordedAtMs: Int64(Self.number(body["recorded_at_ms"]) ?? Double(Date().milliseconds))
            )
            MainActor.assumeIsolated {
                NotificationCenter.default.post(name: .tripLocationDidUpdate, object: update)
            }
        }

        socket.on("trip:status_changed") { data, _ in
            guard let body = data.first as? [String: Any], let tripId = body["trip_id"] as? String else { return }
            let status = body["status"] as? String ?? ""
            MainActor.assumeIsolated {
                TripSessionManager.shared.handleStatusChanged(tripId: tripId)
                NotificationCenter.default.post(name: .tripStatusDidChange, object: nil,
                                                userInfo: ["trip_id": tripId, "status": status])
            }
        }

        socket.on("notification:new") { data, _ in
            guard let body = data.first as? [String: Any], let id = body["id"] as? String else { return }
            let notification = AppNotification(
                id: id,
                type: body["type"] as? String ?? "",
                title: body["title"] as? String ?? "",
                body: body["body"] as? String ?? "",
                tripId: body["trip_id"] as? String,
                studentId: body["student_id"] as? String,
                isRead: false,
                createdAtMs: Int64(Self.number(body["created_at_ms"]) ?? Double(Date().milliseconds))
            )
            MainActor.assumeIsolated {
                NotificationCenter.default.post(name: .appNotificationReceived, object: notification)
            }
        }

        // password_changed | account_disabled: server ngắt socket → về đăng nhập.
        // trip_reassigned: chuyến không còn của phụ xe này, tải lại danh sách chuyến.
        socket.on("session:revoked") { [weak self] data, _ in
            let reason = (data.first as? [String: Any])?["reason"] as? String
            MainActor.assumeIsolated {
                if reason == "trip_reassigned" {
                    TripSessionManager.shared.handleTripReassigned()
                    return
                }
                // Chính máy này vừa đổi mật khẩu: chỉ socket cũ bị ngắt, máy vẫn đăng nhập (US43 AC3).
                if reason == "password_changed", self?.isChangingPasswordHere == true { return }
                self?.disconnect()
                let message = reason == "password_changed"
                    ? "Mật khẩu vừa được đổi, vui lòng đăng nhập lại"
                    : "Tài khoản đã bị khóa, vui lòng liên hệ nhà trường"
                NotificationCenter.default.post(name: .sessionDidExpire,
                                                object: ServerError(status: 401, code: "SESSION_REVOKED", message: message, details: [], retryAfterSeconds: nil))
            }
        }
    }
}
