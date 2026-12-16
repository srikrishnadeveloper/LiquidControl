import 'package:flutter_test/flutter_test.dart';

import 'package:liquid_control/services/wmi_service.dart';

void main() {
  test(
    'explicit demo mode simulates sensor reads and in-memory hardware writes',
    () async {
      final wmi = WmiService();
      expect(await wmi.initialize(), isTrue);

      expect(await wmi.write('SetFanAutoDuty', 1), isTrue);
      expect(await wmi.write('SetFanDuty', 88), isTrue);
      expect(await wmi.write('SetCPUPerformance', 2), isTrue);

      final batch = await wmi.batchRead(const [
        'Fan1Info',
        'Fan2Info',
        'GetFan12RPM',
        'GetCPUFANDuty',
        'GetVGA1FANDuty',
        'GetFANCount',
        'GetFanStatus',
        'GetCPUFANControl',
        'GetCPUPerformance',
      ]);

      expect(batch, isNotNull);
      expect(batch!['GetCPUFANDuty'], 88);
      expect(batch['GetCPUFANControl'], 1);
      expect(batch['GetCPUPerformance'], 2);
      expect(batch['GetFANCount'], 2);

      final battery = await wmi.readBattery();
      expect(battery, isNotNull);
      expect(battery!['estimatedChargePercent'], greaterThan(0));
      expect(battery['powerOnline'], isTrue);

      wmi.dispose();
    },
    skip: !WmiService.isDemoMode,
  );
}
