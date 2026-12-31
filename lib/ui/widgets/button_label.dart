/// A button's text, on one line whatever the text size.
///
/// Two buttons sharing a row on a small phone leave some labels less room than
/// they need, and a plain [Text] then breaks in the middle of the word. This
/// shrinks to fit instead, and is ordinary text whenever there is room.
library;

import 'package:flutter/material.dart';

class ButtonLabel extends StatelessWidget {
  const ButtonLabel(this.text, {super.key});

  final String text;

  @override
  Widget build(BuildContext context) => FittedBox(
        fit: BoxFit.scaleDown,
        child: Text(text, maxLines: 1, softWrap: false),
      );
}
