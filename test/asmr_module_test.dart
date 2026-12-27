import 'dart:io';

import 'package:duanju_app/asmr_module.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('解析内置 bundled-modules/asmr/main.js 配置块', () {
    final source = File('bundled-modules/asmr/main.js').readAsStringSync();
    final config = AsmrModuleConfig.tryParse(source, source: 'bundled');
    expect(config, isNotNull);
    expect(config!.version, '1.0.0');
    expect(config.hosts, [
      'api.asmr.one',
      'api.asmr-100.com',
      'api.asmr-200.com',
      'api.asmr-300.com',
    ]);
    expect(
      config.worksPath('create_date', 1, 20),
      '/api/works?order=create_date&sort=desc&page=1&pageSize=20&subtitle=0',
    );
    expect(
      config.searchPath('耳 语', 'dl_count', 2, 20),
      '/api/search/${Uri.encodeComponent('耳 语')}'
      '?order=dl_count&sort=desc&page=2&pageSize=20&subtitle=0',
    );
    expect(config.tracksPath(123), '/api/tracks/123');
    expect(config.worksKey, 'works');
    expect(config.userAgent, 'Mozilla/5.0');
  });

  test('无配置块或 JSON 坏掉返回 null（调用方回退默认配置）', () {
    expect(AsmrModuleConfig.tryParse('const x = 1;'), isNull);
    expect(
      AsmrModuleConfig.tryParse(
        '// __ASMR_CONFIG_START__\n'
        'const ASMR_MODULE_CONFIG = {oops};\n'
        '// __ASMR_CONFIG_END__',
      ),
      isNull,
    );
  });

  test('字段缺失逐项回退默认值，hosts 归一域名', () {
    final config = AsmrModuleConfig.tryParse(
      '// __ASMR_CONFIG_START__\n'
      'const ASMR_MODULE_CONFIG = {"version":"1.0.1",'
      '"hosts":["https://api.example.com/","api.example.com"]};\n'
      '// __ASMR_CONFIG_END__',
    );
    expect(config, isNotNull);
    expect(config!.version, '1.0.1');
    expect(config.hosts, ['api.example.com']);
    expect(config.worksKey, AsmrModuleConfig.defaults.worksKey);
    expect(
      config.worksPathTemplate,
      AsmrModuleConfig.defaults.worksPathTemplate,
    );
  });
}
