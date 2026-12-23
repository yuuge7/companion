import '../../core/physical_collection.dart';
import '../../core/widgets/collection_fields.dart';
import '../../core/widgets/revealed_error.dart';
import '../services/book_lookup.dart';
import 'book_lookup_screen.dart';

import 'dart:io';

import '../../core/library.dart';

import 'package:flutter/material.dart';
import 'package:image_picker/image_picker.dart';
import 'package:provider/provider.dart';
import 'package:uuid/uuid.dart';

import '../models/book.dart';
import '../models/reading_session.dart';
import '../services/library_model.dart';
import '../services/theme_notifier.dart';
import '../theme/tokens.dart';
import '../widgets/ledger.dart';
import '../widgets/read_dates.dart';
import '../widgets/read_format_fields.dart';
import 'cover_crop_screen.dart';

class AddEditBookScreen extends StatefulWidget {
  const AddEditBookScreen({super.key, this.book, this.lookup});
  final BookLookup? lookup;
  final Book? book;
  @override
  State<AddEditBookScreen> createState() => _AddEditBookScreenState();
}

class _AddEditBookScreenState extends State<AddEditBookScreen> {
  bool _dirty = false;
  final _temporary = <String>[];

  /// Covers a save may still read: one in progress, or one that failed and
  /// can be retried after this screen closes.
  final _inUse = <String>{};
  void _markDirty() {
    if (!_dirty) setState(() => _dirty = true);
  }

  /// setState for edits made outside a form field, which Form.onChanged
  /// does not see.
  void _edit(VoidCallback change) => setState(() {
    change();
    _dirty = true;
  });

  final _form = GlobalKey<FormState>();
  late final _lookup = widget.lookup ?? BookLookup();
  final _fields = <String, TextEditingController>{};
  late BookStatus _status;
  late BookFormat _format;
  late DatePrecision _precision;
  late DateTime _start, _end;
  int? _rating;
  String? _cover, _error;
  bool _saving = false;
  final _details = ExpansibleController();
  late PhysicalCollection _collection;
  @override
  void initState() {
    super.initState();
    final b = widget.book;
    _collection = b?.collection ?? const PhysicalCollection();
    final values = <String, String>{
      'Title': b?.title ?? '',
      'Author': b?.author ?? '',
      'Total pages': b?.totalPages?.toString() ?? '',
      'Subtitle': b?.subtitle ?? '',
      'ISBN': b?.isbn ?? '',
      'Publisher': b?.publisher ?? '',
      'Publication year': b?.year?.toString() ?? '',
      'Language': b?.language ?? '',
      'Series': b?.series ?? '',
      'Series number': b?.seriesNumber ?? '',
      'Tags / genres': b?.tags.join(', ') ?? '',
      'Personal notes': b?.notes ?? '',
      'Why I dropped it': b?.dropReason ?? '',
      'Audio duration (h:mm)': b?.totalMinutes == null
          ? ''
          : formatReadLength(BookFormat.audiobook, b!.totalMinutes),
    };
    for (final e in values.entries) {
      _fields[e.key] = TextEditingController(text: e.value);
    }
    _status = b?.status ?? BookStatus.toRead;
    _format = b?.format ?? BookFormat.paperback;
    final session = b?.openSession ?? b?.sessions.lastOrNull;
    _precision =
        session?.precision ?? context.read<ThemeNotifier>().defaultPrecision;
    _start = session?.startDate ?? DateUtils.dateOnly(DateTime.now());
    _end = session?.endDate ?? DateUtils.dateOnly(DateTime.now());
    _rating = session?.rating;
    _cover = b?.coverImagePath;
  }

  @override
  void dispose() {
    // The picked photo keeps its location metadata and the crop is only a
    // draft; the saved cover is a cleaned copy in app storage.
    for (final path in _temporary) {
      if (!_inUse.contains(path)) File(path).delete().ignore();
    }
    _details.dispose();
    for (final c in _fields.values) {
      c.dispose();
    }
    super.dispose();
  }

  String value(String name) => _fields[name]!.text.trim();
  int? minutes(String text) => parseReadLength(BookFormat.audiobook, text);

  Widget field(
    String name, {
    bool required = false,
    bool number = false,
    int lines = 1,
  }) => Padding(
    padding: const EdgeInsets.only(bottom: 14),
    child: TextFormField(
      key: ValueKey('field-$name'),
      controller: _fields[name],
      maxLines: lines,
      textCapitalization: number
          ? TextCapitalization.none
          : TextCapitalization.sentences,
      keyboardType: number
          ? TextInputType.number
          : (lines > 1 ? TextInputType.multiline : TextInputType.text),
      decoration: InputDecoration(labelText: name),
      validator: (text) {
        final v = text?.trim() ?? '';
        if (required && v.isEmpty) return 'A title is required.';
        if (v.isEmpty) return null;
        if (number && int.tryParse(v) == null && RegExp(r'^\d+$').hasMatch(v)) {
          return 'That number is too large.';
        }
        if (number && (int.tryParse(v) ?? 0) <= 0) {
          return 'Enter a positive whole number.';
        }
        if (name == 'Total pages' && int.parse(v) > 100000) {
          return 'Use at most 100,000 pages.';
        }
        if (name == 'Publication year' && (int.tryParse(v) ?? 10000) > 9999) {
          return 'Enter a valid year.';
        }
        if (name == 'Audio duration (h:mm)' &&
            (minutes(v) == null || minutes(v) == 0)) {
          return 'Use hours:minutes, for example 12:30.';
        }
        return null;
      },
    ),
  );
  Future<void> _findBook() async {
    final result = await Navigator.of(context).push<BookMetadata>(
      MaterialPageRoute(builder: (_) => BookLookupScreen(lookup: _lookup)),
    );
    if (result == null || !mounted) return;
    setState(() => _saving = true);
    String? cover;
    String? warning;
    try {
      final bytes = await _lookup.cover(result.coverUrl);
      if (!mounted) return;
      if (bytes != null) {
        cover = await context.read<LibraryModel>().storage.storeCover(bytes);
      } else if (result.coverUrl.isNotEmpty) {
        warning = 'Details filled. Cover could not be downloaded; add one from Gallery.';
      }
    } catch (_) {
      warning =
          'Details filled. Cover could not be saved; add one from Gallery.';
    }
    if (!mounted) return;
    final duplicate = context.read<LibraryModel>().books.any(
      (b) =>
          b.id != widget.book?.id &&
          ((result.isbn.isNotEmpty &&
                  BookLookup.normalizeIsbn(b.isbn) == result.isbn) ||
              (b.title.toLowerCase() == result.title.toLowerCase() &&
                  b.author.toLowerCase() == result.author.toLowerCase())),
    );
    _edit(() {
      // Only fill what the lookup knows; keep anything else already typed.
      void fill(String name, String? value) {
        if (value != null && value.isNotEmpty) _fields[name]!.text = value;
      }

      fill('Title', result.title);
      fill('Author', result.author);
      fill('ISBN', result.isbn);
      fill('Publisher', result.publisher);
      fill('Publication year', result.year?.toString());
      fill('Total pages', result.pages?.toString());
      if (cover != null) _cover = cover;
      _saving = false;
      _error = duplicate
          ? 'This book may already be in your library. Review before saving.'
          : warning;
    });
  }

  Future<void> _pickCover(ImageSource source) async {
    try {
      final picked = await ImagePicker().pickImage(
        source: source,
        maxWidth: 1600,
        maxHeight: 2400,
      );
      if (picked == null) return;
      _temporary.add(picked.path);
      if (!mounted) return;
      final path = await Navigator.of(context).push<String>(
        MaterialPageRoute(builder: (_) => CoverCropScreen(path: picked.path)),
      );
      if (path == null) return;
      _temporary.add(path);
      if (mounted) _edit(() => _cover = path);
    } catch (_) {
      if (mounted) {
        setState(
          () =>
              _error = 'Could not open the camera or photos. Please try again.',
        );
      }
    }
  }

  Future<void> _save() async {
    if (_saving) return;
    if (!validateLibraryForm(_form)) {
      // The year is the only checked field in the section that can be closed.
      final year = value('Publication year');
      final number = int.tryParse(year);
      if (year.isNotEmpty && (number == null || number < 1 || number > 9999)) {
        _details.expand();
      }
      return;
    }
    final open = widget.book?.openSession;
    // A new total for this edition also applies to the open read, which is
    // where progress is measured from.
    int? openLength = open?.totalLength;
    if (open != null && _status != BookStatus.toRead) {
      final pages = int.tryParse(value('Total pages'));
      final audio = minutes(value('Audio duration (h:mm)'));
      final length = open.isAudio ? audio : pages;
      final before = open.isAudio
          ? widget.book!.totalMinutes
          : widget.book!.totalPages;
      if (length != before) openLength = length;
      final shortest = open.shortestLength;
      if (openLength != null && openLength < shortest) {
        setState(
          () => _error = shortest == open.currentPage
              ? 'Your current read is at ${widget.book!.progressLabel(open.currentPage)}. Enter a total of at least that.'
              : 'Your current read has logged progress up to ${widget.book!.progressLabel(shortest)}. Enter a total of at least that.',
        );
        return;
      }
    }
    if (open != null && _status == BookStatus.toRead) {
      final confirmed = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: const Text('Move to To Read?'),
          content: const Text(
            'Your current read and its progress will be removed.',
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: const Text('Cancel'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(ctx, true),
              child: const Text('Move to To Read'),
            ),
          ],
        ),
      );
      if (confirmed != true || !mounted) return;
    }
    setState(() {
      _saving = true;
      _error = null;
    });
    final library = context.read<LibraryModel>();
    var b = (widget.book ?? Book(id: const Uuid().v4(), title: value('Title')))
        .copyWith(
          title: value('Title'),
          author: value('Author'),
          collection: _collection,
          coverImagePath: _cover,
          totalPages: int.tryParse(value('Total pages')),
          totalMinutes: minutes(value('Audio duration (h:mm)')),
          subtitle: value('Subtitle'),
          isbn: value('ISBN'),
          publisher: value('Publisher'),
          year: int.tryParse(value('Publication year')),
          language: value('Language'),
          series: value('Series'),
          seriesNumber: value('Series number'),
          format: _format,
          tags: value('Tags / genres')
              .split(',')
              .map((e) => e.trim())
              .where((e) => e.isNotEmpty)
              .toSet()
              .toList(),
          notes: value('Personal notes'),
          dropReason: value('Why I dropped it'),
          status: _status,
        );
    var sessions = List<ReadingSession>.of(b.sessions);
    if (_status == BookStatus.toRead) sessions.removeWhere((s) => s.isOpen);
    if (open != null &&
        _status != BookStatus.toRead &&
        openLength != open.totalLength) {
      sessions = sessions
          .map((s) => s.id == open.id ? s.copyWith(totalLength: openLength) : s)
          .toList();
    }
    if (_status == BookStatus.reading && b.openSession == null) {
      sessions.add(
        ReadingSession(
          id: const Uuid().v4(),
          startDate: _start,
          precision: _precision,
          format: _format,
          totalLength: _format == BookFormat.audiobook
              ? b.totalMinutes
              : b.totalPages,
        ),
      );
    } else if (_status == BookStatus.reading) {
      sessions = sessions
          .map(
            (s) => !s.isOpen
                ? s
                : s.copyWith(startDate: _start, precision: _precision),
          )
          .toList();
    }
    if (_status == BookStatus.read) {
      final target =
          sessions.where((s) => s.isOpen).firstOrNull ?? sessions.lastOrNull;
      final page = target != null
          ? target.totalLength ?? target.currentPage
          : (_format == BookFormat.audiobook ? b.totalMinutes : b.totalPages) ??
                0;
      final closed =
          (target ??
                  ReadingSession(
                    id: const Uuid().v4(),
                    startDate: _start,
                    format: _format,
                    totalLength: _format == BookFormat.audiobook
                        ? b.totalMinutes
                        : b.totalPages,
                  ))
              .copyWith(
                startDate: _start,
                endDate: _end,
                rating: _rating,
                precision: _precision,
                currentPage: page,
                // As when finishing from the book page: the pages left count
                // on the day it was finished.
                progress:
                    target != null &&
                        target.isOpen &&
                        page != target.currentPage
                    ? [
                        ...target.progress,
                        ProgressEntry(
                          date: _end,
                          page: page,
                          fromPage: target.currentPage,
                        ),
                      ]
                    : null,
              );
      if (target == null) {
        sessions.add(closed);
      } else {
        sessions = sessions.map((s) => s.id == target.id ? closed : s).toList();
      }
    }
    b = b.copyWith(sessions: sessions);
    final cover = b.coverImagePath;
    if (cover != null) _inUse.add(cover);
    final ok = widget.book == null
        ? await library.addBook(b)
        : await library.updateBook(b);
    // A failed save can be retried after this screen closes, and the retry
    // reads the cover again from where it was picked.
    if (cover != null && (ok || !library.canRetry)) {
      _inUse.remove(cover);
      // Closed while saving: dispose left this draft for the save.
      if (!mounted && _temporary.contains(cover)) {
        File(cover).delete().ignore();
      }
    }
    if (!mounted) return;
    if (ok) {
      Navigator.pop(context);
    } else {
      setState(() {
        _saving = false;
        _error = library.saveError ?? 'Your changes could not be saved.';
      });
    }
  }

  Future<void> _pickDate(bool end) async {
    final today = DateUtils.dateOnly(DateTime.now());
    final initial = DateUtils.dateOnly(end ? _end : _start);
    final picked = await showDatePicker(
      context: context,
      initialDate: initial.isAfter(today) ? today : initial,
      firstDate: end ? DateUtils.dateOnly(_start) : DateTime(1900),
      lastDate: today,
    );
    if (picked == null || !mounted) return;
    _edit(() {
      if (end) {
        _end = _precision == DatePrecision.approximate
            ? snapToMonthEnd(picked)
            : picked;
      } else {
        _start = _precision == DatePrecision.approximate
            ? snapToMonthStart(picked)
            : picked;
        if (_end.isBefore(_start)) _end = _start;
      }
    });
  }

  @override
  Widget build(BuildContext context) => UnsavedChangesGuard(
    dirty: _dirty,
    child: Scaffold(
      appBar: libraryEditorBar(
        context,
        widget.book == null ? 'Add book' : 'Edit book',
        _saving ? null : _save,
      ),
      body: Form(
        key: _form,
        onChanged: _markDirty,
        child: SingleChildScrollView(
          padding: const EdgeInsets.all(20),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              OutlinedButton.icon(
                onPressed: _saving ? null : _findBook,
                icon: const Icon(Icons.manage_search),
                label: const Text('Find by title or scan ISBN'),
              ),
              const SizedBox(height: 20),
              Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Container(
                    width: 80,
                    height: 116,
                    color: context.c.plate,
                    child: _cover != null && File(_cover!).existsSync()
                        ? Image.file(File(_cover!), fit: BoxFit.cover)
                        : const Icon(Icons.book_outlined),
                  ),
                  const SizedBox(width: 16),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        const Text(
                          'Cover stays in app storage. Location metadata is removed.',
                        ),
                        Wrap(
                          spacing: 8,
                          children: [
                            TextButton(
                              onPressed: () => _pickCover(ImageSource.gallery),
                              child: const Text('Gallery'),
                            ),
                            TextButton(
                              onPressed: () => _pickCover(ImageSource.camera),
                              child: const Text('Camera'),
                            ),
                            if (_cover != null)
                              TextButton(
                                onPressed: () => _edit(() => _cover = null),
                                child: const Text('Remove'),
                              ),
                          ],
                        ),
                      ],
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 24),
              field('Title', required: true),
              field('Author'),
              CollectionFields(
                value: _collection,
                onChanged: (v) => _edit(() => _collection = v),
              ),
              const SizedBox(height: 14),
              DropdownButtonFormField<BookFormat>(
                isExpanded: true,
                initialValue: _format,
                decoration: InputDecoration(
                  labelText: widget.book == null
                      ? 'Format for first read'
                      : 'Default format for new reads',
                  helperText: widget.book == null
                      ? null
                      : 'Change each read’s format in reading history.',
                ),
                items: BookFormat.values
                    .map(
                      (f) => DropdownMenuItem(value: f, child: Text(f.label)),
                    )
                    .toList(),
                onChanged: (f) => _edit(() => _format = f!),
              ),
              const SizedBox(height: 14),
              if (_format == BookFormat.audiobook)
                field('Audio duration (h:mm)')
              else
                field('Total pages', number: true),
              DropdownButtonFormField<BookStatus>(
                isExpanded: true,
                initialValue: _status,
                decoration: const InputDecoration(labelText: 'Shelf'),
                items: BookStatus.values
                    .map(
                      (s) => DropdownMenuItem(value: s, child: Text(s.label)),
                    )
                    .toList(),
                onChanged: (s) => _edit(() => _status = s!),
              ),
              const SizedBox(height: 14),
              if (_status == BookStatus.dropped)
                field('Why I dropped it', lines: 3),
              if (_status == BookStatus.reading ||
                  _status == BookStatus.read) ...[
                const SectionHeading('dates'),
                const SizedBox(height: 12),
                SegmentedChoice<DatePrecision>(
                  values: DatePrecision.values,
                  value: _precision,
                  labelOf: (p) => p.label,
                  onChanged: (p) => _edit(() {
                    _precision = p;
                    if (p == DatePrecision.approximate) {
                      _start = snapToMonthStart(_start);
                      _end = snapToMonthEnd(_end);
                    }
                  }),
                ),
                if (_precision != DatePrecision.unknown) ...[
                  ListTile(
                    title: const Text('Started'),
                    subtitle: Text(dateAtPrecision(_start, _precision)),
                    onTap: () => _pickDate(false),
                  ),
                  if (_status == BookStatus.read)
                    ListTile(
                      title: const Text('Finished'),
                      subtitle: Text(dateAtPrecision(_end, _precision)),
                      onTap: () => _pickDate(true),
                    ),
                ] else
                  const Padding(
                    padding: EdgeInsets.all(12),
                    child: Text(
                      'This read counts in all-time totals, without invented dates.',
                    ),
                  ),
              ],
              if (_status == BookStatus.read)
                StarRating(
                  value: _rating,
                  onChanged: (v) => _edit(() => _rating = v),
                ),
              const SizedBox(height: 20),
              ExpansionTile(
                controller: _details,
                // Keep closed fields in the form so they are still checked.
                maintainState: true,
                title: const Text('Book details (optional)'),
                tilePadding: EdgeInsets.zero,
                children: [
                  field('Subtitle'),
                  field('ISBN'),
                  field('Publisher'),
                  field('Publication year', number: true),
                  field('Language'),
                  field('Series'),
                  field('Series number'),
                ],
              ),
              const SizedBox(height: 14),
              field('Tags / genres'),
              field('Personal notes', lines: 4),
              if (_error != null)
                RevealedError(
                  message: _error!,
                  child: Padding(
                    padding: const EdgeInsets.only(bottom: 14),
                    child: Text(
                      _error!,
                      style: TextStyle(color: context.c.danger),
                    ),
                  ),
                ),
              FilledButton(
                key: const ValueKey('save-book'),
                onPressed: _saving ? null : _save,
                child: Text(
                  _saving
                      ? 'Saving…'
                      : widget.book == null
                      ? 'Add to library'
                      : 'Save changes',
                ),
              ),
              const SizedBox(height: 32),
            ],
          ),
        ),
      ),
    ),
  );
}
