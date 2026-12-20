import Flutter
import Foundation
import Network

/// Sends Dart what the system says about power, heat and what the network
/// costs, at once and whenever any of it changes: Low Power Mode, the
/// thermal state, and whether the path is in Low Data Mode (constrained) or
/// cellular / a hotspot (expensive).
final class DeviceConditionsStreamHandler: NSObject, FlutterStreamHandler {
  private var sink: FlutterEventSink?
  private var monitor: NWPathMonitor?
  private var observers: [NSObjectProtocol] = []
  private var constrained = false
  private var expensive = false

  func onListen(
    withArguments arguments: Any?,
    eventSink events: @escaping FlutterEventSink
  ) -> FlutterError? {
    stop()
    sink = events
    let center = NotificationCenter.default
    for name in [
      Notification.Name.NSProcessInfoPowerStateDidChange,
      ProcessInfo.thermalStateDidChangeNotification,
    ] {
      observers.append(
        center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
          self?.send()
        }
      )
    }
    // A monitor cannot be started again once canceled: a new one per listen
    let monitor = NWPathMonitor()
    monitor.pathUpdateHandler = { [weak self] path in
      DispatchQueue.main.async {
        guard let self else { return }
        self.constrained = path.isConstrained
        self.expensive = path.isExpensive
        self.send()
      }
    }
    monitor.start(queue: DispatchQueue(label: "com.PiliPlus.device_conditions"))
    self.monitor = monitor
    send()
    return nil
  }

  func onCancel(withArguments arguments: Any?) -> FlutterError? {
    stop()
    return nil
  }

  private func stop() {
    monitor?.cancel()
    monitor = nil
    for observer in observers {
      NotificationCenter.default.removeObserver(observer)
    }
    observers.removeAll()
    sink = nil
  }

  private func send() {
    let info = ProcessInfo.processInfo
    sink?([
      "lowPower": info.isLowPowerModeEnabled,
      "thermal": info.thermalState.rawValue,
      "constrained": constrained,
      "expensive": expensive,
    ])
  }
}
