import 'dart:io';

import 'package:archive/archive_io.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:zapret_launcher/src/controller.dart';
import 'package:zapret_launcher/src/platform/win32.dart' as win;
import 'package:zapret_launcher/src/settings.dart';
import 'package:zapret_launcher/src/ui/ui.dart';
import 'package:zapret_launcher/src/zapret/bundle.dart';
import 'package:zapret_launcher/src/zapret/install.dart';
import 'package:zapret_launcher/src/zapret/probe.dart';
import 'package:zapret_launcher/src/zapret/releases.dart';
import 'package:zapret_launcher/src/zapret/runner.dart';
import 'package:zapret_launcher/src/zapret/strategy.dart';

import 'helpers.dart';

/// winws.exe понарошку. Драйвер и службы не трогает — важно: настоящие
/// unloadDriver/removeService остановили бы WinDivert на машине, где идут тесты.
class _FakeRunner extends ZapretRunner {
  _FakeRunner(this.root);

  final String root;
  bool alive = true;
  int starts = 0;
  int stops = 0;
  bool rejectNewEngine = false;
  String? serviceExe;
  final serviceChanges = <String>[];

  @override
  RuntimeStatus status() => RuntimeStatus(
    processes: alive
        ? [WinwsProcess(1, ZapretInstall.open(root)!.winws.path)]
        : const [],
    service: serviceExe == null
        ? null
        : win.ServiceInfo(
            state: alive ? win.ServiceState.running : win.ServiceState.stopped,
            binaryPath: '"${p.join(root, 'bin', serviceExe)}"',
          ),
    serviceStrategy: serviceExe == null ? null : 'general',
  );

  @override
  void prepare(ZapretInstall install) {}
  @override
  Future<void> startProcess(
    ZapretInstall install,
    Strategy strategy,
    GameFilter filter,
  ) async {
    await install.validateStrategy(strategy);
    if (rejectNewEngine && install.usesZapret2) {
      throw const ZapretException('Ошибка запуска нового ядра');
    }
    starts++;
    alive = true;
  }

  @override
  Future<void> installService(
    ZapretInstall install,
    Strategy strategy,
    GameFilter filter, {
    bool start = true,
  }) async {
    await install.validateStrategy(strategy);
    serviceExe = p.basename(install.winws.path);
    serviceChanges.add('$serviceExe/$start');
    alive = start;
  }

  @override
  Future<void> stopAll() async {
    stops++;
    alive = false;
  }

  @override
  Future<void> killProcesses() async {}
  @override
  Future<void> unloadDriver() async {}
  @override
  Future<void> removeService({bool cleanupDriver = true}) async {}
}

/// Релиз zapret из готового архива.
class _FakeReleases extends ReleaseClient {
  _FakeReleases(this.version, this.zip);

  final String version;
  final File zip;

  @override
  Future<ReleaseInfo> latest() async => ReleaseInfo(
    version: version,
    zipUrl: Uri.parse('https://example.com/z.zip'),
    pageUrl: Uri.parse('https://example.com'),
  );

  @override
  Future<File> download(
    ReleaseInfo release, {
    void Function(double? progress)? onProgress,
  }) async {
    // installFromZip удаляет папку архива — отдаём копию.
    final dir = Directory.systemTemp.createTempSync('zl-zip-');
    return zip.copySync(p.join(dir.path, 'z.zip'));
  }
}

/// Сайты открываются, пока не поставят «сломанную» версию zapret.
class _FakeProber extends HttpProber {
  _FakeProber(this.brokenWhen);

  final bool Function() brokenWhen;

  @override
  Future<TargetResult> check(ProbeTarget target) async => TargetResult(
    target,
    brokenWhen() && target.group == 'Discord'
        ? ProbeOutcome.blocked
        : ProbeOutcome.ok,
    latency: const Duration(milliseconds: 50),
  );
}

void main() {
  late Directory tmp;
  late String root;
  late File zip;

  void fakeZapret(String dir, String version) {
    final v2 = version == '2.0.0';
    final exe = v2 ? 'winws2.exe' : 'winws.exe';
    File(p.join(dir, 'bin', exe)).createSync(recursive: true);
    File(p.join(dir, 'general.bat')).writeAsStringSync(
      v2
          ? 'start "zapret" /min "%BIN%winws2.exe" --wf-tcp-out=443 %YoutubeWSOptions% ^\r\n\r\n'
                '--lua-init=@"%LUA%blobs.lua" ^\r\n%YoutubeWSProfile% ^\r\n--name="Domain TLS"'
          : '"%BIN%winws.exe" --wf-tcp=80',
    );
    if (v2) {
      for (final script in [
        'blobs.lua',
        'wssize-compensate.lua',
        'wssize-retry.lua',
      ]) {
        File(p.join(dir, 'lua', script)).createSync(recursive: true);
      }
    }
    File(p.join(dir, 'service.bat'))
        .writeAsStringSync('set "LOCAL_VERSION=$version"\r\n');
    File(p.join(dir, 'lists', 'list-general-user.txt'))
      ..createSync(recursive: true)
      ..writeAsStringSync('my.site\r\n');
  }

  setUp(() async {
    tmp = Directory.systemTemp.createTempSync('zl-upd-');
    root = p.join(tmp.path, 'zapret');
    fakeZapret(root, '1.0.0');
    final src = p.join(tmp.path, 'release', 'zapret-2.0.0');
    fakeZapret(src, '2.0.0');
    zip = File(p.join(tmp.path, 'z.zip'));
    final enc = ZipFileEncoder()..create(zip.path);
    await enc.addDirectory(Directory(src));
    await enc.close();
  });
  tearDown(() => tmp.deleteSync(recursive: true));

  Future<AppController> make(
    WidgetTester tester, {
    required bool brokenAfter,
    _FakeRunner? runner,
  }) async {
    late AppController c;
    final store = SettingsStore(path: p.join(tmp.path, 's.json'))
      ..save(
        AppSettings(
          zapretDir: root,
          strategy: 'general',
          autoCheckUpdates: false,
        ),
      );
    c = AppController(
      toasts: ToastController(),
      store: store,
      runner: runner ?? _FakeRunner(root),
      releases: _FakeReleases('2.0.0', zip),
      isElevated: () => true,
      guardFactory: quietGuard,
      watchNetworkEvents: false,
      launcherAutostart: FakeAutostart(),
      prober: _FakeProber(() => brokenAfter && c.install?.version == '2.0.0'),
      // Встроенный zapret — в той же папке; архива в лаунчере нет: обновления только с GitHub.
      builtinZapretDir: root,
      bundle: ZapretBundle(Directory(p.join(tmp.path, 'no-bundle'))),
    );
    await tester.runAsync(() async {
      c.init();
      await Future<void>.delayed(const Duration(milliseconds: 50));
    });
    return c;
  }

  testWidgets('новая версия работает — остаётся, прежняя сохранена', (
    tester,
  ) async {
    final c = await make(tester, brokenAfter: false);
    await tester.runAsync(() => c.checkUpdates(silent: true));
    expect(c.install!.version, '2.0.0');
    expect(c.running, isTrue);
    expect(c.previousZapretVersion, '1.0.0');
    expect(
      File(p.join(root, 'lists', 'list-general-user.txt')).readAsStringSync(),
      'my.site\r\n',
    );
    c.dispose();
    c.toasts.dispose();
  });

  testWidgets(
    'ошибка запуска 2.0 возвращает прежние файлы и работающий процесс',
    (tester) async {
      final runner = _FakeRunner(root)..rejectNewEngine = true;
      final c = await make(tester, brokenAfter: false, runner: runner);
      await tester.runAsync(() => c.checkUpdates(silent: true));
      expect(c.running, isTrue);
      expect(runner.starts, 1);
      expect(ZapretInstall.open(root)!.version, '1.0.0');
      expect(c.install!.version, '1.0.0');
      expect(c.settings.skippedZapretVersion, '2.0.0');
      c.dispose();
      c.toasts.dispose();
    },
  );

  for (final started in [true, false]) {
    testWidgets(
      'служба при обновлении и откате сохраняет состояние start=$started',
      (tester) async {
        final runner = _FakeRunner(root)
          ..alive = started
          ..serviceExe = 'winws.exe';
        final c = await make(tester, brokenAfter: false, runner: runner);
        await tester.runAsync(() => c.installLatest());
        expect(c.install!.version, '2.0.0');
        await tester.runAsync(() => c.rollbackZapret());
        expect(c.install!.version, '1.0.0');
        expect(runner.serviceChanges, [
          'winws2.exe/$started',
          'winws.exe/$started',
        ]);
        expect(runner.alive, started);
        c.dispose();
        c.toasts.dispose();
      },
    );
  }

  testWidgets('неполный Lua-пакет отклоняется до остановки 1.x', (
    tester,
  ) async {
    final src = Directory(p.join(tmp.path, 'release', 'zapret-2.0.0'));
    File(p.join(src.path, 'lua', 'blobs.lua')).deleteSync();
    await tester.runAsync(() async {
      final enc = ZipFileEncoder()..create(zip.path);
      await enc.addDirectory(src);
      await enc.close();
    });
    final runner = _FakeRunner(root);
    final c = await make(tester, brokenAfter: false, runner: runner);
    await tester.runAsync(() => c.checkUpdates(silent: true));
    expect(runner.stops, 0);
    expect(c.running, isTrue);
    expect(ZapretInstall.open(root)!.version, '1.0.0');
    expect(c.previousZapretVersion, isNull);
    c.dispose();
    c.toasts.dispose();
  });

  test(
    'режимы YouTube WS разворачиваются в аргументы, выбор переживает откат',
    () async {
      final installed = await installFromZip(
        await zip.copy(p.join(tmp.createTempSync('dl-').path, 'z.zip')),
        Directory(root),
      );
      final strategy = installed.strategyById('general')!;
      expect(installed.readYoutubeWsMode(), YoutubeWsMode.disorder);
      for (final mode in YoutubeWsMode.values) {
        installed.writeYoutubeWsMode(mode);
        final args = await installed.argsFor(strategy, const GameFilter());
        expect(args.last, '--name=Domain TLS');
        expect(args, contains(r'--lua-init=@..\lua\blobs.lua'));
        expect(args.any((s) => s.isEmpty || s.contains('%')), isFalse);
        expect(
          args.contains('--name=GooglevideoWS'),
          mode != YoutubeWsMode.disabled,
        );
        expect(
          args.contains('--blob=gz:0x00000000'),
          mode == YoutubeWsMode.fake,
        );
      }
      await swapWithPrevious(Directory(root));
      final again = await swapWithPrevious(Directory(root));
      expect(again.readYoutubeWsMode(), YoutubeWsMode.disorder2);
    },
  );

  testWidgets('новая версия сломала Discord — откат и больше не ставится', (
    tester,
  ) async {
    final c = await make(tester, brokenAfter: true);
    await tester.runAsync(() => c.checkUpdates(silent: true));
    expect(c.install!.version, '1.0.0');
    expect(c.running, isTrue);
    expect(c.settings.skippedZapretVersion, '2.0.0');
    expect(c.previousZapretVersion, '2.0.0');

    // Следующая проверка эту версию сама не ставит.
    await tester.runAsync(() => c.checkUpdates(silent: true));
    expect(c.install!.version, '1.0.0');

    // А вручную — можно.
    await tester.runAsync(() => c.installLatest());
    expect(c.install!.version, '2.0.0');
    c.dispose();
    c.toasts.dispose();
  });

  testWidgets('автообновление выключено — только оповещение', (tester) async {
    final c = await make(tester, brokenAfter: false);
    c.setAutoUpdateZapret(false);
    await tester.runAsync(() => c.checkUpdates(silent: true));
    expect(c.install!.version, '1.0.0');
    expect(c.updateAvailable, isTrue);
    c.dispose();
    c.toasts.dispose();
  });
}
