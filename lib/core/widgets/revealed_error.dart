import 'package:flutter/material.dart';

/// A form error that scrolls itself into view when it appears or changes.
/// Editors save from the app bar, far above an error at the end of the form.
class RevealedError extends StatefulWidget {
  const RevealedError({super.key, required this.message, required this.child});

  final String message;
  final Widget child;

  @override
  State<RevealedError> createState() => _RevealedErrorState();
}

class _RevealedErrorState extends State<RevealedError> {
  @override
  void initState() {
    super.initState();
    _reveal();
  }

  @override
  void didUpdateWidget(RevealedError old) {
    super.didUpdateWidget(old);
    if (old.message != widget.message) _reveal();
  }

  void _reveal() => WidgetsBinding.instance.addPostFrameCallback((_) {
    if (!mounted) return;
    Scrollable.ensureVisible(
      context,
      alignment: 0.5,
      duration: const Duration(milliseconds: 200),
    );
  });

  @override
  Widget build(BuildContext context) => widget.child;
}
