import 'package:flutter/material.dart';

class SharedStarRating extends StatelessWidget {
  const SharedStarRating({
    super.key,
    required this.value,
    this.onChanged,
    this.halfStars = false,
    this.size = 24,
    this.filledColor,
    this.emptyColor,
  });
  final num value;
  final ValueChanged<num>? onChanged;

  /// Tapping a star again picks half of it, and a third tap clears the rating.
  /// Every step is one plain button, so it also works with a screen reader.
  final bool halfStars;
  static const halfStarHint = 'Tap a star again for half a star.';
  final double size;
  final Color? filledColor, emptyColor;

  num _next(int star) => halfStars && value == star
      ? star - .5
      : value == star || (halfStars && value == star - .5)
      ? 0
      : star;

  @override
  Widget build(BuildContext context) => Semantics(
    label: value == 0 ? 'Not rated' : 'Rated $value out of 5',
    child: Wrap(
      children: List.generate(5, (i) {
        final n = i + 1;
        final next = _next(n);
        return Semantics(
          button: onChanged != null,
          label: next == 0 ? 'Clear rating' : 'Rate $next out of 5',
          onTap: onChanged == null ? null : () => onChanged!(next),
          excludeSemantics: true,
          child: Tooltip(
            message: next == 0 ? 'Clear rating' : '$next out of 5',
            child: InkResponse(
              onTap: onChanged == null ? null : () => onChanged!(next),
              child: SizedBox(
                width: 44,
                height: 44,
                child: Icon(
                  n <= value
                      ? Icons.star_rounded
                      : n - .5 <= value
                      ? Icons.star_half_rounded
                      : Icons.star_outline_rounded,
                  size: size,
                  color: n - .5 <= value
                      ? filledColor ?? Theme.of(context).colorScheme.onSurface
                      : emptyColor ?? Theme.of(context).dividerColor,
                ),
              ),
            ),
          ),
        );
      }),
    ),
  );
}
