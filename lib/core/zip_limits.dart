import 'dart:typed_data';

import 'package:archive/archive.dart';

/// Raised mid-inflate. Deliberately not a [FormatException]: the archive
/// package turns those into a silent empty result while decoding.
class _Oversized implements Exception {
  const _Oversized();
}

/// Memory sink that stops as soon as it holds more than [limit] bytes.
class _CappedOutput extends OutputMemoryStream {
  _CappedOutput(this.limit);
  final int limit;

  void _check() {
    if (length > limit) throw const _Oversized();
  }

  @override
  void writeByte(int value) {
    super.writeByte(value);
    _check();
  }

  @override
  void writeBytes(List<int> bytes, {int? length}) {
    super.writeBytes(bytes, length: length);
    _check();
  }

  @override
  void writeStream(InputStream stream) {
    super.writeStream(stream);
    _check();
  }

  @override
  void writeBackReference(int distance, int count) {
    super.writeBackReference(distance, count);
    _check();
  }
}

/// Checks the central directory of [bytes] before anything is inflated.
///
/// The archive package reads a Unix symbolic link's target while decoding,
/// capped only by the size its header declares, so a link entry could
/// inflate to gigabytes before [readZipEntry] sees it. Throws [unsafe] for
/// links and for entries that together declare more than [limit] bytes.
void checkZipHeaders(Uint8List bytes, int limit, Exception Function() unsafe) {
  final directory = ZipDirectory()..read(InputMemoryStream(bytes));
  var declared = 0;
  for (final header in directory.fileHeaders) {
    final link =
        header.versionMadeBy >> 8 == 3 &&
        (header.externalFileAttributes >> 16) & 0xF000 == 0xA000;
    declared += header.uncompressedSize;
    if (link || header.uncompressedSize < 0 || declared > limit) {
      throw unsafe();
    }
  }
}

/// Inflates [file] into at most [limit] bytes, so a small archive cannot
/// expand to gigabytes, and throws [tooLarge] past that. The archive package
/// also stops at the size an entry declares; this cap holds even if a
/// future version did not.
Uint8List readZipEntry(
  ArchiveFile file,
  int limit,
  Exception Function() tooLarge,
) {
  if (limit < 0) throw tooLarge();
  final out = _CappedOutput(limit);
  try {
    file.writeContent(out);
  } on _Oversized {
    throw tooLarge();
  } on ArchiveLimitException {
    // The entry inflates past the size its header declares.
    throw tooLarge();
  }
  return Uint8List.fromList(out.getBytes());
}
