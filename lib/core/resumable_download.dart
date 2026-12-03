part of 'network.dart';

String _digest(String value) => sha256.convert(utf8.encode(value)).toString();

class _ByteRange {
  final int offset;
  final bool hasHash;
  final String? source, etag;
  String? responseSource;
  _ByteRange(this.offset, this.hasHash, this.source, this.etag);

  bool sameSource(Uri uri) => source == _digest(uri.toString());
  bool allows(Uri uri) =>
      offset > 0 && (hasHash || etag != null && sameSource(uri));
}

String? _strongEtag(HttpClientResponse response) {
  final tag = response.headers.value(HttpHeaders.etagHeader);
  return tag != null && tag.startsWith('"') && tag.endsWith('"') ? tag : null;
}

extension _ResumableDownload on OfficialNetwork {
  Future<void> _downloadResumable(
    DownloadFile item,
    CancellationToken token,
    void Function(int)? onBytes,
    void Function(int)? onCachedBytes,
    void Function(double)? onFraction,
  ) async {
    token.check();
    final file = File(item.path);
    if (await item.matches(file, verify: settings.verifyDownloads)) {
      onCachedBytes?.call(await file.length());
      return;
    }
    await file.parent.create(recursive: true);
    final directory = token.downloadDirectory;
    final hashes = {...item.hashes, 'sha1': ?item.hash};
    final hasHash = hashes.isNotEmpty;
    final identity = _digest(
      jsonEncode([
        item.size,
        for (final key in hashes.keys.toList()..sort()) [key, hashes[key]],
        if (!hasHash) item.url,
      ]),
    );
    final partial = File(
      directory == null
          ? '${file.path}.part'
          : p.join(
              directory,
              '${_digest(p.normalize(p.absolute(file.path)))}.part',
            ),
    );
    final sidecar = File('${partial.path}.json');
    final sidecarTemp = File('${sidecar.path}.tmp');
    await partial.parent.create(recursive: true);
    for (final candidate in [partial, sidecar, sidecarTemp]) {
      final type = await FileSystemEntity.type(
        candidate.path,
        followLinks: false,
      );
      if (type != FileSystemEntityType.notFound &&
          type != FileSystemEntityType.file) {
        throw FileSystemException('下载缓存位置无效', candidate.path);
      }
    }

    Future<void> clear() async {
      if (await partial.exists()) await partial.delete();
      if (await sidecar.exists()) await sidecar.delete();
    }

    Future<void> publish() async {
      token.check();
      try {
        await partial.rename(file.path);
      } on FileSystemException {
        if (directory == null) rethrow;
        // The task's cache and the game directory may be on different disks.
        final staging = await file.parent.createTemp('.fyl-download-');
        try {
          final copy = await partial.copy(p.join(staging.path, 'file'));
          token.check();
          await copy.rename(file.path);
        } finally {
          await staging.delete(recursive: true);
        }
      }
      await clear();
    }

    final original = await partial.exists() ? await partial.length() : 0;
    var reusable = original;
    final urls = [item.url, ...item.alternativeUrls];
    var attempt = 0;
    try {
      await _retry(
        () async {
          final url = urls[attempt++ % urls.length];
          for (var pass = 0; pass < 2; pass++) {
            Json? metadata;
            try {
              if (await sidecar.exists()) {
                metadata = jsonDecode(await sidecar.readAsString()) as Json;
              }
            } on FormatException {
              // A crash during a sidecar write invalidates the old partial.
            } on TypeError {
              // An invalid sidecar is discarded together with its partial.
            }
            var offset =
                metadata?['identity'] == identity && await partial.exists()
                ? await partial.length()
                : 0;
            final savedTotal = metadata?['total'];
            if (offset > 0 &&
                (savedTotal is int && offset > savedTotal ||
                    item.size != null && offset > item.size!)) {
              offset = 0;
            }
            if (offset == 0) {
              await clear();
              reusable = 0;
              onFraction?.call(0);
            }
            final range = _ByteRange(
              offset,
              hasHash,
              metadata?['source'] is String
                  ? metadata!['source'] as String
                  : null,
              metadata?['etag'] is String ? metadata!['etag'] as String : null,
            );
            final (response, release) = await _get(
              url,
              token,
              range: range,
              binary: true,
            );
            RandomAccessFile? output;
            try {
              final encoding = response.headers.value(
                HttpHeaders.contentEncodingHeader,
              );
              final identityEncoding =
                  encoding == null || encoding.toLowerCase() == 'identity';
              final tag = _strongEtag(response);
              int? total;
              int? end;
              final status = response.statusCode;
              if (status == HttpStatus.partialContent) {
                final match = RegExp(r'^bytes (\d+)-(\d+)/(\d+)$').firstMatch(
                  response.headers.value(HttpHeaders.contentRangeHeader) ?? '',
                );
                final start = int.tryParse(match?.group(1) ?? '');
                end = int.tryParse(match?.group(2) ?? '');
                total = int.tryParse(match?.group(3) ?? '');
                if (!identityEncoding ||
                    start != offset ||
                    end == null ||
                    total == null ||
                    end < offset ||
                    end >= total ||
                    item.size != null && total != item.size ||
                    savedTotal is int && total != savedTotal ||
                    response.contentLength >= 0 &&
                        response.contentLength != end - offset + 1 ||
                    !hasHash && tag != null && tag != range.etag) {
                  await clear();
                  await _body(response, token).drain<void>();
                  continue;
                }
              } else if (status == HttpStatus.requestedRangeNotSatisfiable) {
                total = int.tryParse(
                  RegExp(r'^bytes \*/(\d+)$')
                          .firstMatch(
                            response.headers.value(
                                  HttpHeaders.contentRangeHeader,
                                ) ??
                                '',
                          )
                          ?.group(1) ??
                      '',
                );
                await _body(response, token).drain<void>();
                if (total == offset &&
                    (hasHash || tag != null && tag == range.etag) &&
                    await item.matches(partial)) {
                  await publish();
                  onCachedBytes?.call(reusable.clamp(0, offset));
                  return;
                }
                await clear();
                continue;
              } else {
                offset = 0;
                reusable = 0;
                total = identityEncoding && response.contentLength >= 0
                    ? response.contentLength
                    : item.size;
              }

              final writer = output = await partial.open(
                mode: offset == 0 ? FileMode.write : FileMode.append,
              );
              if (identityEncoding &&
                  (hasHash ||
                      tag != null ||
                      offset > 0 && range.etag != null)) {
                await sidecarTemp.writeAsString(
                  jsonEncode({
                    'identity': identity,
                    'source': range.responseSource,
                    'etag': tag ?? (offset == 0 ? null : range.etag),
                    'total': total,
                  }),
                  flush: true,
                );
                await sidecarTemp.rename(sidecar.path);
              } else if (await sidecar.exists()) {
                await sidecar.delete();
              }
              var count = offset;
              void reportFraction() {
                final length = item.size ?? total;
                if (length != null && length > 0) {
                  onFraction?.call((count / length).clamp(0, 1).toDouble());
                }
              }

              reportFraction();
              await for (final bytes in _body(response, token)) {
                token.check();
                count += bytes.length;
                if (end != null && count > end + 1 ||
                    total != null && count > total ||
                    item.size != null && count > item.size!) {
                  await writer.close();
                  output = null;
                  await clear();
                  throw const FormatException('文件大小与官方清单不符');
                }
                await writer.writeFrom(bytes);
                onBytes?.call(bytes.length);
                reportFraction();
              }
              await writer.close();
              output = null;
              token.check();
              if (total != null && count != total ||
                  end != null && count != end + 1) {
                throw const FormatException('文件大小与官方清单不符');
              }
              if (!await item.matches(
                partial,
                verify: offset > 0 || settings.verifyDownloads,
              )) {
                await clear();
                if (offset > 0 && pass == 0) continue;
                throw const FormatException('文件完整性校验失败');
              }
              await publish();
              if (offset > 0 && reusable > 0) {
                onCachedBytes?.call(reusable.clamp(0, offset));
              }
              return;
            } finally {
              release();
              await output?.close();
            }
          }
          throw const FormatException('下载范围无效');
        },
        token,
        minimumRetries: urls.length - 1,
      );
    } finally {
      if (await sidecarTemp.exists()) await sidecarTemp.delete();
      if (token.cancelled && !token.keepPartial || !await sidecar.exists()) {
        await clear();
      }
    }
  }
}
