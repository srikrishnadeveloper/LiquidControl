import 'package:flutter_test/flutter_test.dart';

import 'package:liquid_control/controllers/fan_controller.dart';
import 'package:liquid_control/models/system_data.dart';
import 'package:liquid_control/services/system_monitor.dart';
import 'package:liquid_control/services/wmi_service.dart';

class FakeWmiService extends WmiService {
  FakeWmiService(this.batch);

  final Map<String, int>? batch;

  static const methods = [
    'Fan1Info',
    'Fan2Info',
    'GetFan12RPM',
    'GetCPUFANDuty',
    'GetVGA1FANDuty',
    'GetFANCount',
    'GetFanStatus',
    'GetCPUFANControl',
    'GetCPUPerformance',
  ];

  @override
  bool get isReady => true;

  @override
  List<String> get availableMethods => methods;

  @override
  Future<Map<String, int>?> batchRead(List<String> methods) async => batch;

  final List<String> writeLog = [];
  int failedAutoResets = 0;

  @override
  Future<bool> write(String method, int data) async {
    writeLog.add('$method:$data');
    if (method == 'SetFanAutoDuty' && data == 0 && failedAutoResets > 0) {
      failedAutoResets--;
      return false;
    }
    return true;
  }

  @override
  Future<bool> ping() async => true;
}

class StaticMonitor extends SystemMonitor {
  StaticMonitor({required super.wmi, required this.snapshot});

  SystemSnapshot snapshot;

  @override
  SystemSnapshot get current => snapshot;
}

int packedFanInfo(int temp, int duty, [int maxDuty = 100]) =>
    (temp << 16) | (duty << 8) | maxDuty;

Future<void> waitUntil(
  bool Function() condition, {
  int timeoutMs = 2500,
}) async {
  final deadline = DateTime.now().add(Duration(milliseconds: timeoutMs));
  while (!condition()) {
    if (DateTime.now().isAfter(deadline)) {
      fail('Timed out waiting for controller condition');
    }
    await Future<void>.delayed(const Duration(milliseconds: 25));
  }
}

void main() {
  test(
    'negative batch entries are failures, not all-ones hardware telemetry',
    () {
      final sanitized = sanitizeWmiBatchResults({
        'Fan1Info': -1,
        'Fan2Info': packedFanInfo(57, 44),
        'GetFan12RPM': 0xFFFFFFFF,
        'NotNumeric': 'bad',
        'TooLarge': 0x100000000,
      });

      expect(sanitized.containsKey('Fan1Info'), isFalse);
      expect(sanitized['Fan2Info'], packedFanInfo(57, 44));
      expect(sanitized['GetFan12RPM'], 0xFFFFFFFF);
      expect(sanitized.containsKey('NotNumeric'), isFalse);
      expect(sanitized.containsKey('TooLarge'), isFalse);
    },
  );

  test(
    'missing core sensor payloads broadcast invalid state without polluting history',
    () async {
      final wmi = FakeWmiService({'Fan1Info': packedFanInfo(58, 50)});
      final monitor = SystemMonitor(
        wmi: wmi,
        pollInterval: const Duration(seconds: 30),
      );
      final received = <SystemSnapshot>[];
      final sub = monitor.snapshots.listen(received.add);

      monitor.start();
      await Future<void>.delayed(const Duration(milliseconds: 20));

      expect(monitor.current.fan1InfoValid, isTrue);
      expect(monitor.current.fan2InfoValid, isFalse);
      expect(monitor.current.fan12RPMValid, isFalse);
      expect(monitor.current.coreTelemetryValid, isFalse);
      expect(monitor.current.missingCoreSensorMethods, [
        'Fan2Info',
        'GetFan12RPM',
      ]);
      expect(monitor.history.cpuTemp.length, 0);
      expect(monitor.sessionStats.totalErrors, 1);
      expect(received, hasLength(1));

      await sub.cancel();
      monitor.dispose();
    },
  );

  test(
    'a total batch failure publishes explicit unknown sensor state',
    () async {
      final wmi = FakeWmiService(null);
      final monitor = SystemMonitor(
        wmi: wmi,
        pollInterval: const Duration(seconds: 30),
      );

      monitor.start();
      await Future<void>.delayed(const Duration(milliseconds: 20));

      expect(monitor.current.sensorStateKnown, isTrue);
      expect(monitor.current.coreTelemetryValid, isFalse);
      expect(monitor.current.missingCoreSensorMethods, [
        'Fan1Info',
        'Fan2Info',
        'GetFan12RPM',
      ]);
      expect(monitor.history.cpuTemp.length, 0);
      expect(monitor.sessionStats.totalErrors, 1);

      monitor.dispose();
    },
  );

  test(
    'valid core sensor payloads still parse and record truthful telemetry',
    () async {
      final rpmUnits = (200 << 16) | 180;
      final wmi = FakeWmiService({
        'Fan1Info': packedFanInfo(58, 50),
        'Fan2Info': packedFanInfo(54, 46),
        'GetFan12RPM': rpmUnits,
      });
      final monitor = SystemMonitor(
        wmi: wmi,
        pollInterval: const Duration(seconds: 30),
      );

      monitor.start();
      await Future<void>.delayed(const Duration(milliseconds: 20));

      expect(monitor.current.coreTelemetryValid, isTrue);
      expect(monitor.current.cpuTemp, 58);
      expect(monitor.current.gpuTemp, 54);
      expect(monitor.current.fan1Duty, 50);
      expect(monitor.current.fan2Duty, 46);
      expect(monitor.current.fan1RPM, 3200);
      expect(monitor.current.fan2RPM, 2880);
      expect(monitor.current.cpuFanDutyValid, isFalse);
      expect(monitor.current.autoMode, isFalse);
      expect(monitor.history.cpuTemp.length, 1);
      expect(monitor.sessionStats.totalErrors, 0);

      monitor.dispose();
    },
  );

  test('a valid all-ones CPU duty read is explicit EC auto evidence', () async {
    final rpmUnits = (200 << 16) | 180;
    final wmi = FakeWmiService({
      'Fan1Info': packedFanInfo(58, 50),
      'Fan2Info': packedFanInfo(54, 46),
      'GetFan12RPM': rpmUnits,
      'GetCPUFANDuty': 0xFFFFFFFF,
    });
    final monitor = SystemMonitor(
      wmi: wmi,
      pollInterval: const Duration(seconds: 30),
    );

    monitor.start();
    await Future<void>.delayed(const Duration(milliseconds: 20));

    expect(monitor.current.cpuFanDutyValid, isTrue);
    expect(monitor.current.autoMode, isTrue);

    monitor.dispose();
  });

  test(
    'thermal sensor loss resets manual fan control to EC auto without fake duty writes',
    () async {
      final wmi = FakeWmiService(const {});
      final monitor = StaticMonitor(
        wmi: wmi,
        snapshot: SystemSnapshot(
          sensorStateKnown: true,
          fan1InfoValid: false,
          fan2InfoValid: true,
        ),
      );
      final controller = FanController(wmi: wmi, monitor: monitor);

      await controller.setFixedDuty(80);
      controller.start();

      final deadline = DateTime.now().add(const Duration(seconds: 2));
      while (controller.mode != FanMode.auto_ &&
          DateTime.now().isBefore(deadline)) {
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }

      expect(controller.mode, FanMode.auto_);
      expect(wmi.writeLog, contains('SetFanAutoDuty:0'));
      expect(wmi.writeLog, isNot(contains('SetFanDuty:80')));
      expect(controller.statusMessage, contains('Thermal sensor loss'));

      await controller.dispose();
    },
  );

  test(
    'a failed EC-auto reset is retried instead of falsely reported complete',
    () async {
      final wmi = FakeWmiService(const {});
      final monitor = StaticMonitor(
        wmi: wmi,
        snapshot: SystemSnapshot(
          sensorStateKnown: true,
          fan1InfoValid: true,
          fan2InfoValid: true,
          fan12RPMValid: true,
          cpuTemp: 50,
          gpuTemp: 50,
        ),
      );
      final controller = FanController(wmi: wmi, monitor: monitor);

      await controller.setFixedDuty(80);
      controller.start();
      await waitUntil(() => wmi.writeLog.contains('SetFanDuty:80'));

      wmi.failedAutoResets = 1;
      monitor.snapshot = SystemSnapshot(
        sensorStateKnown: true,
        fan1InfoValid: false,
        fan2InfoValid: true,
      );

      await waitUntil(
        () =>
            controller.mode == FanMode.auto_ &&
            wmi.writeLog.where((entry) => entry == 'SetFanAutoDuty:0').length >=
                2,
        timeoutMs: 3500,
      );

      expect(controller.statusMessage, contains('EC auto restored'));
      expect(wmi.writeLog, contains('SetFanAutoDuty:1'));
      expect(wmi.writeLog, contains('SetFanDuty:80'));

      await controller.dispose();
    },
  );
}
