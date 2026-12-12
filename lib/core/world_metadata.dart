import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

// Keep the original binary payload (including mod tags and numeric widths).
// Only splice the named string when renaming a world.
class WorldMetadata {
  final Uint8List bytes;
  final bool compressed;
  final values = <String, Object>{};
  int _offset = 0, _start = -1, _end = -1, _budget = 2000000;
  static const _limit = 32 * 1024 * 1024;

  WorldMetadata._(this.bytes, this.compressed) {
    if (_number(1) != 10) throw const FormatException('NBT');
    _string();
    _read(10, '', 0);
    if (_offset != bytes.length || !values.containsKey('Data')) {
      throw const FormatException('level.dat');
    }
  }

  static Future<WorldMetadata> read(File file) async {
    if (await file.length() > _limit) throw const FormatException('level.dat');
    final raw = await file.readAsBytes();
    final compressed = raw.length >= 2 && raw[0] == 31 && raw[1] == 139;
    if (!compressed) return WorldMetadata._(raw, false);
    final out = BytesBuilder(copy: false);
    await for (final chunk in Stream<List<int>>.value(
      raw,
    ).transform(gzip.decoder)) {
      if (out.length + chunk.length > _limit) {
        throw const FormatException('level.dat');
      }
      out.add(chunk);
    }
    return WorldMetadata._(out.takeBytes(), true);
  }

  int _take(int count) {
    final pos = _offset;
    if (count < 0 || (_offset += count) > bytes.length) {
      throw const FormatException('NBT');
    }
    return pos;
  }

  int _number(int size) {
    final data = ByteData.sublistView(bytes);
    final pos = _take(size);
    return switch (size) {
      1 => data.getUint8(pos),
      2 => data.getUint16(pos),
      4 => data.getInt32(pos),
      _ => data.getInt64(pos),
    };
  }

  String _string() {
    final n = _number(2);
    final pos = _take(n);
    // Java DataInput uses modified UTF-8 (surrogate pairs encoded separately).
    final units = <int>[];
    for (var i = pos; i < _offset;) {
      final b = bytes[i++];
      if (b < 128) {
        units.add(b);
        continue;
      }
      if (b >= 240) {
        return utf8.decode(bytes.sublist(pos, _offset), allowMalformed: true);
      }
      final count = b < 224 ? 1 : 2;
      var u = b & (count == 1 ? 31 : 15);
      for (var j = 0; j < count; j++) {
        if (i >= _offset || bytes[i] & 192 != 128) {
          throw const FormatException('UTF');
        }
        u = (u << 6) | (bytes[i++] & 63);
      }
      units.add(u);
    }
    return String.fromCharCodes(units);
  }

  void _read(int type, String? path, int depth) {
    if (depth > 128 || --_budget < 0) throw const FormatException('NBT');
    switch (type) {
      case 1:
      case 2:
      case 3:
      case 4:
        final v = _number(1 << (type - 1));
        if (path != null) values[path] = v;
      case 5:
      case 6:
        _take(type == 5 ? 4 : 8);
      case 7:
      case 11:
      case 12:
        _take(
          _number(4) *
              (type == 7
                  ? 1
                  : type == 11
                  ? 4
                  : 8),
        );
      case 8:
        final start = _offset;
        if (path == 'Data/LevelName' || path == 'Data/Version/Name') {
          values[path!] = _string();
          if (path == 'Data/LevelName') {
            _start = start;
            _end = _offset;
          }
        } else {
          _take(_number(2));
        }
      case 9:
        final child = _number(1), n = _number(4);
        if (n < 0 || n > _budget) throw const FormatException('NBT');
        for (var i = 0; i < n; i++) {
          _read(child, null, depth + 1);
        }
      case 10:
        if (path == 'Data') values['Data'] = true;
        while (true) {
          final child = _number(1);
          if (child == 0) break;
          String? next;
          if (path == '' ||
              path == 'Data' ||
              path == 'Data/Version' ||
              path == 'Data/WorldGenSettings') {
            final name = _string();
            if (!name.contains('/')) next = path == '' ? name : '$path/$name';
          } else {
            _take(_number(2));
          }
          _read(child, next, depth + 1);
        }
      default:
        throw const FormatException('NBT');
    }
  }

  List<int> renamed(String name) {
    if (_start < 0 || name.trim().isEmpty || name.length > 128) {
      throw const FormatException('LevelName');
    }
    final data = <int>[];
    for (final u in name.codeUnits) {
      if (u > 0 && u < 128) {
        data.add(u);
        continue;
      }
      if (u >= 2048) {
        data.add(224 | (u >> 12));
        data.add(128 | ((u >> 6) & 63));
      } else {
        data.add(192 | (u >> 6));
      }
      data.add(128 | (u & 63));
    }
    final result = BytesBuilder()
      ..add(bytes.sublist(0, _start))
      ..add([data.length >> 8, data.length & 255])
      ..add(data)
      ..add(bytes.sublist(_end));
    return compressed ? gzip.encode(result.takeBytes()) : result.takeBytes();
  }
}
