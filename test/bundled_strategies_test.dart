import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:zapret_launcher/src/zapret/bundle.dart';
import 'package:zapret_launcher/src/zapret/install.dart';
import 'package:zapret_launcher/src/zapret/releases.dart';

void main() {
  final bundle = ZapretBundle(Directory('assets/zapret'));
  test(
    'стратегии из встроенного релиза запускаются с настройками лаунчера',
    () async {
      final tmp = await Directory.systemTemp.createTemp('zapret bundle ');
      addTearDown(() => tmp.delete(recursive: true));
      final install = await installFromZip(
        await bundle.copyZip(),
        Directory(p.join(tmp.path, 'zapret')),
      );
      expect(install.version, bundle.version);
      expect(install.usesZapret2, isTrue);
      for (final mode in YoutubeWsMode.values) {
        install.writeYoutubeWsMode(mode);
        for (final strategy in install.strategies) {
          await install.validateStrategy(strategy);
          final args = await install.argsFor(
            strategy,
            install.readGameFilter(),
          );
          final scenario = '${strategy.id} / ${mode.id}';
          expect(args, contains('--new'), reason: scenario);
          expect(
            args.contains('--name=GooglevideoWS'),
            mode != YoutubeWsMode.disabled,
            reason: scenario,
          );
          if (Platform.isWindows) {
            final result = await Process.run(install.winws.path, [
              '--chdir',
              '--dry-run',
              ...args,
            ], workingDirectory: tmp.path);
            expect(
              result.exitCode,
              0,
              reason: '$scenario\n${result.stdout}\n${result.stderr}',
            );
          }
        }
      }
    },
    skip: bundle.version == null
        ? 'Для проверки нужен архив из tool/fetch_zapret.ps1'
        : false,
    timeout: const Timeout(Duration(minutes: 3)),
  );
}
