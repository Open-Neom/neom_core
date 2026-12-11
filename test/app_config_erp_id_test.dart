import 'package:flutter_test/flutter_test.dart';
import 'package:neom_core/app_config.dart';
import 'package:neom_core/app_properties.dart';
import 'package:neom_core/utils/enums/app_in_use.dart';

void main() {
  tearDown(() {
    AppConfig.instance.appInUse = AppInUse.o;
    AppProperties.appProperties = <String, dynamic>{};
  });

  group('AppConfig.currentErpId', () {
    test('preserves legacy emxi_lecturas for EMXI and Open Neom', () {
      AppProperties.appProperties = <String, dynamic>{'hubName': 'emxi'};
      AppConfig.instance.appInUse = AppInUse.e;
      expect(AppConfig.instance.currentErpId, 'emxi_lecturas');

      AppConfig.instance.appInUse = AppInUse.o;
      expect(AppConfig.instance.currentErpId, 'emxi_lecturas');
    });

    test('preserves legacy gigmeout for Gigmeout', () {
      AppProperties.appProperties = <String, dynamic>{'hubName': 'gigmeout.com'};
      AppConfig.instance.appInUse = AppInUse.g;
      expect(AppConfig.instance.currentErpId, 'gigmeout');
    });

    test('resolves dynamic hubName for Itzli, Letrograf and external BYOF tenants', () {
      AppConfig.instance.appInUse = AppInUse.i;
      AppProperties.appProperties = <String, dynamic>{'hubName': 'Itzli'};
      expect(AppConfig.instance.currentErpId, 'itzli');

      AppConfig.instance.appInUse = AppInUse.a;
      AppProperties.appProperties = <String, dynamic>{'hubName': '  Estudio-Norte  '};
      expect(AppConfig.instance.currentErpId, 'estudio-norte');
    });

    test('falls back cleanly to <app>_erp when hubName is absent', () {
      AppConfig.instance.appInUse = AppInUse.b;
      AppProperties.appProperties = <String, dynamic>{};
      expect(AppConfig.instance.currentErpId, 'b_erp');

      AppConfig.instance.appInUse = AppInUse.a;
      expect(AppConfig.instance.currentErpId, 'a_erp');
    });
  });
}
