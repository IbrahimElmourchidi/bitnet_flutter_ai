import 'dart:js_interop';

import 'device_inspector.dart';

/// Web implementation of [DeviceInspector] using `navigator.deviceMemory`.
///
/// `navigator.deviceMemory` is a coarse hint (0.25 / 0.5 / 1 / 2 / 4 / 8 GB).
/// Firefox and Safari do not expose it: the RAM is then reported as 0, which
/// means "unknown" on the web.
class WebDeviceInspector extends DeviceInspector {
  const WebDeviceInspector();

  @override
  Future<int> totalPhysicalRamBytes() async {
    final gb = _deviceMemory;
    if (gb == null) return 0; // unknown
    return (gb * 1024 * 1024 * 1024).toInt();
  }
}

@JS('navigator.deviceMemory')
external JSNumber? get _deviceMemoryJS;

double? get _deviceMemory {
  final v = _deviceMemoryJS;
  if (v == null) return null;
  return v.toDartDouble;
}

/// Singleton exposed via [DeviceInspector.instance].
const DeviceInspector deviceInspectorInstance = WebDeviceInspector();
