import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:archive/archive_io.dart';
import 'package:http/http.dart' as http;
import 'package:path/path.dart' as p;

import '../app_info.dart';
import 'install.dart';

/// Официальный репозиторий. Качаем только отсюда.
const zapretRepo = 'Flowseal/zapret-discord-youtube';

class ReleaseInfo {
  const ReleaseInfo({
    required this.version,
    required this.zipUrl,
    this.size,
    required this.pageUrl,
  });

  final String version;
  final Uri zipUrl;
  final int? size;
  final Uri pageUrl;
}

class ReleaseException implements Exception {
  const ReleaseException(this.message);

  final String message;

  @override
  String toString() => message;
}

/// Сравнение версий вида 1.10.3. Положительное — a новее b.
int compareVersions(String a, String b) {
  List<int> parts(String v) => v
      .split(RegExp(r'[^0-9]+'))
      .where((s) => s.isNotEmpty)
      .map(int.parse)
      .toList();
  final x = parts(a);
  final y = parts(b);
  for (var i = 0; i < x.length || i < y.length; i++) {
    final d = (i < x.length ? x[i] : 0) - (i < y.length ? y[i] : 0);
    if (d != 0) return d;
  }
  return 0;
}

class ReleaseClient {
  ReleaseClient({http.Client? client}) : _http = client ?? http.Client();

  final http.Client _http;

  static const _headers = {
    'User-Agent': '${AppInfo.name}/${AppInfo.version}',
    'Accept': 'application/vnd.github+json',
    'Cache-Control': 'no-cache',
  };

  /// Последний релиз. Сначала GitHub API; если он не ответил (например,
  /// исчерпан лимит запросов), — version.txt из репозитория и прямая ссылка.
  Future<ReleaseInfo> latest() async {
    try {
      final r = await _http
          .get(
            Uri.parse(
              'https://api.github.com/repos/$zapretRepo/releases/latest',
            ),
            headers: _headers,
          )
          .timeout(const Duration(seconds: 10));
      if (r.statusCode == 200) {
        final json = jsonDecode(r.body) as Map<String, dynamic>;
        final tag = (json['tag_name'] as String).trim();
        final assets = (json['assets'] as List).cast<Map<String, dynamic>>();
        final zip = assets.where(
          (a) => (a['name'] as String).toLowerCase().endsWith('.zip'),
        );
        if (zip.isNotEmpty) {
          return ReleaseInfo(
            version: tag,
            zipUrl: Uri.parse(zip.first['browser_download_url'] as String),
            size: zip.first['size'] as int?,
            pageUrl: Uri.parse(json['html_url'] as String),
          );
        }
      }
    } on Object {
      // Переходим к запасному способу.
    }
    final r = await _http
        .get(
          Uri.parse(
            'https://raw.githubusercontent.com/$zapretRepo/main/.service/version.txt',
          ),
          headers: _headers,
        )
        .timeout(const Duration(seconds: 10));
    if (r.statusCode != 200) {
      throw const ReleaseException(
        'GitHub не ответил. Проверьте интернет и попробуйте ещё раз',
      );
    }
    final v = r.body.trim();
    return ReleaseInfo(
      version: v,
      zipUrl: Uri.parse(
        'https://github.com/$zapretRepo/releases/download/$v/zapret-discord-youtube-$v.zip',
      ),
      pageUrl: Uri.parse('https://github.com/$zapretRepo/releases/tag/$v'),
    );
  }

  /// Скачивает архив релиза во временную папку. [onProgress] — доля от 0 до 1
  /// (null, если размер неизвестен).
  Future<File> download(
    ReleaseInfo release, {
    void Function(double? progress)? onProgress,
  }) async {
    final req = http.Request('GET', release.zipUrl)
      ..headers.addAll({'User-Agent': _headers['User-Agent']!});
    final resp = await _http.send(req).timeout(const Duration(seconds: 20));
    if (resp.statusCode != 200) {
      throw ReleaseException(
        'Не удалось скачать zapret ${release.version}: ответ ${resp.statusCode}',
      );
    }
    final total = resp.contentLength ?? release.size;
    final dir = await Directory.systemTemp.createTemp('zapret-launcher-');
    final file = File(p.join(dir.path, 'zapret-${release.version}.zip'));
    final sink = file.openWrite();
    var received = 0;
    try {
      await for (final chunk in resp.stream.timeout(
        const Duration(seconds: 30),
      )) {
        sink.add(chunk);
        received += chunk.length;
        onProgress?.call(total != null && total > 0 ? received / total : null);
      }
    } finally {
      await sink.close();
    }
    if (total != null && received != total) {
      throw const ReleaseException('Загрузка оборвалась. Попробуйте ещё раз');
    }
    return file;
  }

  /// Список адресов IPSet из репозитория (то же, что «Update IPSet List» в service.bat).
  Future<String> fetchIpsetList() async {
    final r = await _http
        .get(
          Uri.parse(
            'https://raw.githubusercontent.com/$zapretRepo/refs/heads/main/.service/ipset-service.txt',
          ),
          headers: _headers,
        )
        .timeout(const Duration(seconds: 15));
    if (r.statusCode != 200 || r.body.trim().isEmpty) {
      throw const ReleaseException('Не удалось скачать список адресов');
    }
    return r.body;
  }

  /// Файл hosts из репозитория (то же, что «Update Hosts File» в service.bat).
  Future<String> fetchRepoHosts() async {
    final r = await _http
        .get(
          Uri.parse(
            'https://raw.githubusercontent.com/$zapretRepo/refs/heads/main/.service/hosts'
            '?t=${DateTime.now().millisecondsSinceEpoch}',
          ),
          headers: _headers,
        )
        .timeout(const Duration(seconds: 10));
    if (r.statusCode != 200 || r.body.trim().isEmpty) {
      throw const ReleaseException('Не удалось скачать hosts из репозитория');
    }
    return r.body;
  }

  void close() => _http.close();
}

/// Где лежит прежняя версия zapret после обновления: рядом, `<папка>.previous`.
/// Рядом — значит на том же диске: переименование работает всегда.
Directory previousVersionDir(Directory target) =>
    Directory('${target.path}.previous');

/// Распаковывает архив релиза в [target], сохраняя пользовательские файлы
/// прежней версии и режим IPSet. Прежняя версия остаётся в [previousVersionDir] —
/// к ней можно вернуться. [beforeReplace] вызывается после подготовки файлов.
Future<ZapretInstall> installFromZip(
  File zip,
  Directory target, {
  bool keepPrevious = true,
  Future<void> Function(ZapretInstall)? beforeReplace,
}) async {
  await target.parent.create(recursive: true);
  final staging = await target.parent.createTemp('.zapret-new-');
  final extracted = Directory(p.join(staging.path, 'release'));
  final backup = previousVersionDir(target);
  final displaced = Directory(p.join(staging.path, 'previous'));
  final previous = ZapretInstall.open(target.path);
  final keep = keepPrevious && previous != null;
  final old = keep ? backup : Directory(p.join(staging.path, 'old'));
  var cleanup = true;
  try {
    await _extractZip(zip, extracted);
    final candidate = _findInstall(extracted);
    if (candidate == null) {
      throw const ReleaseException(
        'В архиве нужны bin с winws.exe или winws2.exe и стратегия general*.bat',
      );
    }
    await _transferSettings(target, candidate);
    await beforeReplace?.call(candidate);

    // Обе копии остаются на диске до успешного переименования.
    if (keep && backup.existsSync()) await backup.rename(displaced.path);
    var movedOld = false;
    try {
      if (target.existsSync()) {
        await target.rename(old.path);
        movedOld = true;
      }
      await candidate.root.rename(target.path);
    } on FileSystemException {
      cleanup = false;
      if (movedOld) await old.rename(target.path);
      if (displaced.existsSync()) await displaced.rename(backup.path);
      cleanup = true;
      rethrow;
    }
    return ZapretInstall.open(target.path)!;
  } finally {
    for (final dir in [if (cleanup) staging, zip.parent]) {
      try {
        await dir.delete(recursive: true);
      } on FileSystemException {
        // Временный файл может быть ещё занят.
      }
    }
  }
}

/// Меняет местами текущую и прежнюю версии после проверки и остановки ядра.
Future<ZapretInstall> swapWithPrevious(
  Directory target, {
  Future<void> Function(ZapretInstall)? beforeReplace,
}) async {
  final backup = previousVersionDir(target);
  final candidate = ZapretInstall.open(backup.path);
  if (candidate == null) {
    throw const ReleaseException('Прежней версии zapret нет');
  }
  await _transferSettings(target, candidate);
  await beforeReplace?.call(candidate);
  final tmp = Directory(
    '${target.path}.swap-${DateTime.now().microsecondsSinceEpoch}',
  );
  await target.rename(tmp.path);
  try {
    await backup.rename(target.path);
    try {
      await tmp.rename(backup.path);
    } on FileSystemException {
      await target.rename(backup.path);
      rethrow;
    }
  } on FileSystemException {
    await tmp.rename(target.path);
    rethrow;
  }
  return ZapretInstall.open(target.path)!;
}

Future<void> _transferSettings(
  Directory source,
  ZapretInstall destination,
) async {
  for (final rel in ZapretInstall.preservedFiles) {
    final src = File(p.join(source.path, rel));
    if (src.existsSync()) {
      final dst = File(p.join(destination.root.path, rel));
      await dst.parent.create(recursive: true);
      await src.copy(dst.path);
    }
  }
  destination.ensureUserLists();
  final mode = ZapretInstall.open(source.path)?.readIpsetMode();
  if (mode != null) destination.setIpsetMode(mode);
}

Future<void> _extractZip(File zip, Directory out) async {
  final input = InputFileStream(zip.path);
  try {
    final archive = ZipDecoder().decodeStream(input);
    final outPath = p.canonicalize(out.path);
    for (final entry in archive) {
      final dest = p.normalize(p.join(outPath, entry.name));
      if (!p.isWithin(outPath, dest)) {
        throw ReleaseException('Подозрительный путь в архиве: ${entry.name}');
      }
      if (entry.isDirectory) {
        await Directory(dest).create(recursive: true);
        continue;
      }
      if (!entry.isFile) continue;
      await File(dest).parent.create(recursive: true);
      await File(dest).writeAsBytes(entry.readBytes() ?? const []);
    }
  } finally {
    await input.close();
  }
}

ZapretInstall? _findInstall(Directory dir) {
  final root = ZapretInstall.open(dir.path);
  if (root != null || !dir.existsSync()) return root;
  for (final entry in dir.listSync(followLinks: false).whereType<Directory>()) {
    final nested = ZapretInstall.open(entry.path);
    if (nested != null) return nested;
  }
  return null;
}
