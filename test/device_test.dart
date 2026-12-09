import 'package:aio_hub_psm_vpn/system.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('deviceIdFromGuid', () {
    test('derives AIO- + 20 hex chars from a MachineGuid', () {
      final id = deviceIdFromGuid('a1b2c3d4-e5f6-7890-abcd-ef1234567890');
      expect(id, 'AIO-A1B2C3D4E5F67890ABCD');
      expect(RegExp(r'^AIO-[A-Z0-9]{16,20}$').hasMatch(id), true);
    });

    test('same guid always gives the same id', () {
      const guid = '00112233-4455-6677-8899-aabbccddeeff';
      expect(deviceIdFromGuid(guid), deviceIdFromGuid(guid));
    });

    test('too-short guid gives empty', () {
      expect(deviceIdFromGuid('abc'), '');
    });
  });
}
