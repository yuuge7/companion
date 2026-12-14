enum Ownership {
  untracked('Not tracked'),
  owned('Owned'),
  borrowed('Borrowed'),
  wishlist('Not owned');

  const Ownership(this.label);
  final String label;
}

class PhysicalCollection {
  const PhysicalCollection({
    this.ownership = Ownership.untracked,
    this.shelf = '',
    this.borrowedFrom = '',
    this.lentTo = '',
    this.totalVolumes,
    this.volumes = const [],
  });

  final Ownership ownership;
  final String shelf, borrowedFrom, lentTo;
  final int? totalVolumes;
  final List<int> volumes;
  static const maxVolumes = 10000;
  static bool isValidTotal(int? total) =>
      total != null && total >= 1 && total <= maxVolumes;

  /// Never builds the range: cost depends on [volumes] only.
  bool get hasMissingVolumes {
    final total = totalVolumes;
    if (total == null || total < 1) return false;
    final cap = total > maxVolumes ? maxVolumes : total;
    return volumes.where((v) => v >= 1 && v <= cap).toSet().length < cap;
  }

  List<int> get missingVolumes {
    final total = totalVolumes;
    if (total == null) return const [];
    // Defensive cap: a huge total must never materialise millions of numbers.
    final cap = total > maxVolumes ? maxVolumes : total;
    final present = volumes.toSet();
    return [
      for (var i = 1; i <= cap; i++)
        if (!present.contains(i)) i,
    ];
  }

  /// At most [limit] missing volume numbers, with '…' when there are more.
  /// Stops after [limit] + 1 gaps, so a long series costs no more than a
  /// short one.
  String missingPreview(int limit) {
    final total = totalVolumes;
    if (total == null) return '';
    final cap = total > maxVolumes ? maxVolumes : total;
    final present = volumes.toSet();
    final missing = <int>[];
    for (var i = 1; i <= cap && missing.length <= limit; i++) {
      if (!present.contains(i)) missing.add(i);
    }
    return '${missing.take(limit).join(', ')}${missing.length > limit ? '…' : ''}';
  }

  bool get isTracked =>
      ownership != Ownership.untracked ||
      shelf.isNotEmpty ||
      borrowedFrom.isNotEmpty ||
      lentTo.isNotEmpty ||
      totalVolumes != null ||
      volumes.isNotEmpty;
  String get summary => [
    ownership.label,
    if (shelf.isNotEmpty) shelf,
    if (borrowedFrom.isNotEmpty) 'Borrowed from $borrowedFrom',
    if (lentTo.isNotEmpty) 'Lent to $lentTo',
    // Volumes outside the series' length are not counted towards it.
    if (totalVolumes != null)
      '${volumes.where((v) => v >= 1 && v <= totalVolumes!).toSet().length} of $totalVolumes volumes',
  ].join(' · ');

  PhysicalCollection copyWith({
    Ownership? ownership,
    String? shelf,
    String? borrowedFrom,
    String? lentTo,
    int? totalVolumes,
    bool clearTotal = false,
    List<int>? volumes,
  }) => PhysicalCollection(
    ownership: ownership ?? this.ownership,
    shelf: shelf ?? this.shelf,
    borrowedFrom: borrowedFrom ?? this.borrowedFrom,
    lentTo: lentTo ?? this.lentTo,
    totalVolumes: clearTotal
        ? null
        : isValidTotal(totalVolumes)
        ? totalVolumes
        : this.totalVolumes,
    volumes: List.unmodifiable(volumes ?? this.volumes),
  );

  Map<String, dynamic> toJson() => {
    'ownership': ownership.name,
    'shelf': shelf,
    'borrowedFrom': borrowedFrom,
    'lentTo': lentTo,
    'totalVolumes': totalVolumes,
    'volumes': volumes,
  };
  factory PhysicalCollection.fromJson(Object? value) {
    if (value == null) return const PhysicalCollection();
    if (value is! Map) {
      throw const FormatException('Invalid collection details.');
    }
    final total = value['totalVolumes'];
    final volumes = value['volumes'] ?? [];
    if ((total != null && (total is! int || total < 1 || total > 10000)) ||
        volumes is! List ||
        volumes.any((v) => v is! int || v < 1 || v > 10000)) {
      throw const FormatException('Invalid volume numbers.');
    }
    return PhysicalCollection(
      ownership:
          Ownership.values.asNameMap()[value['ownership']] ??
          Ownership.untracked,
      shelf: value['shelf'] as String? ?? '',
      borrowedFrom: value['borrowedFrom'] as String? ?? '',
      lentTo: value['lentTo'] as String? ?? '',
      totalVolumes: total as int?,
      volumes: List.unmodifiable(volumes.cast<int>().toSet().toList()..sort()),
    );
  }

  static final _volumePart = RegExp(r'^(\d{1,6})(?:\s*-\s*(\d{1,6}))?$');

  static List<int> parseVolumes(String text) {
    // Ranges are merged before expanding, so overlapping wide ranges cost
    // no more than the 10,000 volumes they can cover.
    final ranges = <(int, int)>[];
    final parts = text
        .split(',')
        .map((s) => s.trim())
        .where((s) => s.isNotEmpty)
        .toList();
    // Runs on every keystroke: a pasted wall of ranges must not stall typing.
    if (parts.length > 1000) {
      throw const FormatException('Use at most 1,000 volume ranges.');
    }
    for (final part in parts) {
      final match = _volumePart.firstMatch(part);
      if (match == null) {
        throw const FormatException('Use volumes like 1-4, 7, 9.');
      }
      final first = int.parse(match[1]!);
      final last = int.parse(match[2] ?? match[1]!);
      if (first < 1 || last < first || last > 10000) {
        throw const FormatException(
          'Volumes must be between 1 and 10,000, in ascending ranges.',
        );
      }
      ranges.add((first, last));
    }
    ranges.sort((a, b) => a.$1.compareTo(b.$1));
    final result = <int>[];
    var next = 1;
    for (final (first, last) in ranges) {
      for (var i = first < next ? next : first; i <= last; i++) {
        result.add(i);
      }
      if (last + 1 > next) next = last + 1;
    }
    return result;
  }
}
