import 'package:flutter_test/flutter_test.dart';
import 'package:moneyfly/core/api/server_pool.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('旧版域名池缓存按主机名迁移到新列表（不因删除 dy 而串到别的服务器）',
      () async {
    SharedPreferences.setMockInitialValues({
      'serverPoolIndex': 2, // 旧列表下标 2 = sub.moneyfly.dpdns.org
      'serverPoolRank': '0,2,5',
      'serverPoolUserPin': 'https://new.moneyfly.dpdns.org/api/v1',
      'serverPoolHasWorking': true,
    });
    final pool = ServerPool.instance;
    await pool.ensureLoaded();

    // 新列表：0=moneyfly.dpdns.org, 1=sub.moneyfly.dpdns.org, ...
    expect(pool.activeIndex, 1);
    expect(pool.activeBase, 'https://sub.moneyfly.dpdns.org/api/v1');
    expect(pool.userPinnedBase, 'https://new.moneyfly.dpdns.org/api/v1');

    final prefs = await SharedPreferences.getInstance();
    expect(prefs.getBool('serverPoolDomainsV2'), isTrue);
    expect(prefs.getInt('serverPoolIndex'), 1);
  });

  group('服务器地址脱敏', () {
    test('隐藏中间字符、保留 TLD，不出现完整域名', () {
      const host = 'moneyfly.dpdns.org';
      final masked = ServerPool.maskHost(host);
      expect(masked, isNot(host));
      expect(masked, isNot(contains('moneyfly')));
      expect(masked, isNot(contains('dpdns')));
      expect(masked, endsWith('.org'));
      expect(masked, contains('***'));
    });

    test('不同子域名仍能区分，但都不暴露明文', () {
      final a = ServerPool.maskHost('sub.moneyfly.dpdns.org');
      final b = ServerPool.maskHost('new.moneyfly.dpdns.org');
      expect(a, isNot(b));
      expect(a, isNot(contains('moneyfly')));
      expect(b, isNot(contains('moneyfly')));
      expect(a, isNot(contains('sub.')));
      expect(b, isNot(contains('new.')));
    });

    test('maskBase 保留自定义端口，同时隐藏主机名 / IP', () {
      final custom = ServerPool.maskBase('https://panel.example.com/api/v1');
      expect(custom, isNot(contains('panel.example.com')));
      expect(custom, contains('***'));

      final local = ServerPool.maskBase('http://192.168.1.5:8000');
      expect(local, isNot(contains('192.168')));
      expect(local, endsWith(':8000'));
    });
  });

  group('内置服务器编号', () {
    test('按域名池顺序编号，自定义/未知返回 -1', () {
      final pool = ServerPool.instance;
      expect(pool.builtinIndexOfHost('moneyfly.dpdns.org'), 0);
      expect(pool.builtinIndexOfHost('sub.moneyfly.dpdns.org'), 1);
      expect(pool.builtinIndexOfHost('dy.moneyfly.top'), isNull);
      expect(pool.builtinIndexOf('https://fastora.top/api/v1'), 4);
      expect(pool.builtinIndexOf('https://my.example.com/api/v1'), -1);
    });

    test('内置 5 台服务器，序号连续且与 all 对应', () {
      final pool = ServerPool.instance;
      expect(pool.all, hasLength(5));
      for (var i = 0; i < pool.all.length; i++) {
        expect(pool.builtinIndexOf(pool.all[i]), i);
      }
    });
  });
}
